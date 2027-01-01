require 'rails_helper'

RSpec.describe Captain::Conversation::ResponseBuilderJob, type: :job do
  let(:account) { create(:account, custom_attributes: { plan_name: 'startups' }) }
  let(:inbox) { create(:inbox, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }

  describe '#perform' do
    let(:conversation) { create(:conversation, inbox: inbox, account: account, status: :pending) }
    let(:mock_llm_chat_service) { instance_double(Captain::Llm::AssistantChatService) }
    let(:mock_agent_runner_service) { instance_double(Captain::Assistant::AgentRunnerService) }
    let(:mock_action_classifier_service) { instance_double(Captain::Llm::AssistantActionClassifierService) }
    let(:mock_false_promise_service) { instance_double(Captain::Llm::AssistantFalsePromiseService) }
    let(:assistant_model) { Llm::Models.default_model_for('assistant') }
    let!(:responding_to_message) { create(:message, conversation: conversation, content: 'Hello', message_type: :incoming) }
    let(:v2_response_parts) { [{ 'text' => 'Hey, welcome to Captain V2', 'citation_indexes' => [] }] }

    before do
      allow(ChatwootApp).to receive(:chatwoot_cloud?).and_return(true)
      allow(inbox).to receive(:captain_active?).and_return(true)
      allow(Captain::Llm::AssistantChatService).to receive(:new).and_return(mock_llm_chat_service)
      allow(mock_llm_chat_service).to receive(:generate_response).and_return({ 'response' => 'Hey, welcome to Captain Specs' })
      allow(Captain::Assistant::AgentRunnerService).to receive(:new).and_return(mock_agent_runner_service)
      allow(mock_agent_runner_service).to receive(:generate_response).and_return({
                                                                                   'response_parts' => v2_response_parts,
                                                                                   'response' => 'Hey, welcome to Captain V2',
                                                                                   'reasoning' => 'A friendly greeting'
                                                                                 })
      allow(mock_agent_runner_service).to receive(:last_run_result).and_return(nil)
      allow(mock_agent_runner_service).to receive(:response_discarded?).and_return(false)
      allow(mock_agent_runner_service).to receive(:handoff_completed?).and_return(false)
      allow(Captain::Llm::AssistantActionClassifierService).to receive(:new).and_return(mock_action_classifier_service)
      allow(mock_action_classifier_service).to receive(:classify).and_return({ 'action' => 'continue' })
      allow(Captain::Llm::AssistantFalsePromiseService).to receive(:new).and_return(mock_false_promise_service)
      allow(mock_false_promise_service).to receive(:detect).and_return({ 'decision' => 'safe', 'reason' => 'safe_response' })
      stub_request(:post, %r{/chat/completions})
        .to_return(status: 200, headers: { 'Content-Type' => 'application/json' },
                   body: { choices: [{ message: { role: 'assistant', content: 'Summary' } }] }.to_json)
    end

    context 'when a visitor asks for a person' do
      before do
        account.enable_features!('captain_integration_v2')
        conversation.contact.update!(email: nil)
        responding_to_message.update!(sender: conversation.contact, content: 'Let me talk to a human, please.')
      end

      def public_replies(from = conversation) = from.messages.outgoing.where(private: false).order(:id)

      it 'hands over right away and asks for the address the team can answer to' do
        expect(Captain::Assistant::AgentRunnerService).not_to receive(:new)
        described_class.perform_now(conversation, assistant, responding_to_message.id)

        handoff, form = public_replies.to_a
        expect(conversation.reload).to be_open
        expect(handoff.content).to eq(I18n.t('conversations.captain.handoff'))
        expect(form).to be_form
        expect(form.content_attributes['items'].pluck('name')).to include('email')
        expect(form.additional_attributes).to include('captain_attention_intent' => 'answer_complete')
      end

      context 'when a colleague was asked already' do
        before do
          assistant.update!(config: assistant.config.merge('continue_while_waiting' => true))
          conversation.update!(status: :open)
        end

        # A new conversation of an AI inbox starts as pending, whatever status it is created with.
        def another_waiting_conversation
          create(:conversation, account: account, inbox: inbox).tap do |waiting|
            waiting.update!(status: :open)
            waiting.contact.update!(email: nil)
          end
        end

        it 'lets the assistant answer instead of staying silent' do
          described_class.perform_now(conversation, assistant, responding_to_message.id)

          expect(public_replies.pluck(:content)).to eq(['Hey, welcome to Captain V2'])
        end

        it 'repeats the fixed message when the assistant is paused or a rule keeps it from answering' do
          assistant.update!(config: assistant.config.merge('reply_policy' => { 'transfer_phrases' => ['licence dispute'] }))
          responding_to_message.update!(content: 'What about my licence dispute?')
          expect(Captain::Assistant::AgentRunnerService).not_to receive(:new)
          described_class.perform_now(conversation, assistant, responding_to_message.id)
          expect(public_replies.first.content).to eq(I18n.t('conversations.captain.handoff'))

          paused = another_waiting_conversation
          Captain::Conversation::AutomationGuard.new(paused).pause!
          request = create(:message, conversation: paused, account: account, inbox: inbox, message_type: :incoming, sender: paused.contact,
                                     content: 'Let me talk to a human, please.')
          described_class.perform_now(paused, assistant, request.id)
          expect(public_replies(paused).first.content).to eq(I18n.t('conversations.captain.handoff'))
        end

        it 'keeps a restricted topic from the assistant, also when they ask for a person about it' do
          assistant.update!(config: assistant.config.merge('reply_policy' => { 'transfer_phrases' => ['licence dispute'] }))
          responding_to_message.update!(content: 'Let me talk to a human about my licence dispute')
          expect(Captain::Assistant::AgentRunnerService).not_to receive(:new)
          described_class.perform_now(conversation, assistant, responding_to_message.id)

          expect(public_replies.first.content).to eq(I18n.t('conversations.captain.handoff'))
        end

        it 'sends the fixed message when the answer fails, is empty or is not allowed to be sent' do
          failures = [
            -> { { 'response' => 'conversation_handoff', 'error' => true, 'error_reason' => 'timeout' } },
            -> { { 'response' => '', 'response_parts' => [] } },
            -> { { 'response' => 'Could you try asking that another way?', 'reply_replaced' => true } },
            -> { raise StandardError, 'provider down' }
          ]
          failures.each do |failure|
            waiting = another_waiting_conversation
            request = create(:message, conversation: waiting, account: account, inbox: inbox, message_type: :incoming, sender: waiting.contact,
                                       content: 'Let me talk to a human, please.')
            allow(mock_agent_runner_service).to receive(:generate_response) { failure.call }
            described_class.perform_now(waiting, assistant, request.id)

            expect(public_replies(waiting).pluck(:content_type)).to eq(%w[text form])
            expect(public_replies(waiting).first.content).to eq(I18n.t('conversations.captain.handoff'))
          end
        end

        it 'does not take the early welcome for an answer' do
          allow(mock_agent_runner_service).to receive(:generate_response) do
            Captain::Reply::EarlyWelcome.post(assistant: assistant, conversation: conversation, text: 'Hi, welcome!',
                                              responding_to_message_id: responding_to_message.id)
            { 'response' => 'conversation_handoff', 'error' => true, 'error_reason' => 'timeout' }
          end
          described_class.perform_now(conversation, assistant, responding_to_message.id)

          expect(public_replies.pluck(:content).first(2)).to eq(['Hi, welcome!', I18n.t('conversations.captain.handoff')])
        end

        it 'sends no second message on a channel where the greeting is part of the answer' do
          elsewhere = create(:conversation, account: account, inbox: create(:channel_api, account: account).inbox)
          create(:captain_inbox, inbox: elsewhere.inbox, captain_assistant: assistant)
          elsewhere.update!(status: :open)
          request = create(:message, conversation: elsewhere, account: account, inbox: elsewhere.inbox, message_type: :incoming,
                                     sender: elsewhere.contact, content: 'Let me talk to a human, please.')
          allow(mock_agent_runner_service).to receive(:generate_response)
            .and_return({ 'welcome' => 'Hi!', 'response' => 'The team knows and will write here.',
                          'response_parts' => [{ 'text' => 'The team knows and will write here.', 'citation_indexes' => [] }] })
          described_class.perform_now(elsewhere, assistant, request.id)

          expect(public_replies(elsewhere).count).to eq(1)
          expect(public_replies(elsewhere).first.additional_attributes['captain_segment_kinds']).to include('greeting')
        end

        it 'names the colleague instead of an answer that claims something was sent' do
          allow(mock_agent_runner_service).to receive(:generate_response).and_return({ 'response' => "I've sent your request to the team." })
          described_class.perform_now(conversation, assistant, responding_to_message.id)

          expect(public_replies.pluck(:content)).to eq([I18n.t('conversations.captain.handoff')])
        end

        it 'stays silent when a colleague takes over or closes the chat while the answer fails' do
          [->(chat) { chat.add_labels(['human-active']) }, ->(chat) { chat.update!(status: :resolved) }].each do |step_in|
            waiting = another_waiting_conversation
            request = create(:message, conversation: waiting, account: account, inbox: inbox, message_type: :incoming, sender: waiting.contact,
                                       content: 'Let me talk to a human, please.')
            allow(mock_agent_runner_service).to receive(:generate_response) do
              step_in.call(Conversation.find(waiting.id))
              { 'response' => 'conversation_handoff', 'error' => true, 'error_reason' => 'timeout' }
            end
            described_class.perform_now(waiting, assistant, request.id)

            expect(public_replies(waiting)).to be_empty
          end
        end

        it 'does not tell them to ask for a person when the spending limit stops the answer' do
          allow_any_instance_of(Captain::Conversation::AutomationGuard).to receive(:exhausted?).and_return(true) # rubocop:disable RSpec/AnyInstance
          described_class.perform_now(conversation, assistant, responding_to_message.id)

          expect(public_replies.first.content).to eq(I18n.t('conversations.captain.handoff'))
          expect(Captain::Conversation::AutomationGuard.new(conversation)).to be_paused
        end

        it 'answers once when a failed attempt is repeated' do
          allow(mock_agent_runner_service).to receive(:generate_response).and_raise(Faraday::BadRequestError, 'bad request')
          described_class.perform_now(conversation, assistant, responding_to_message.id)
          expect(public_replies.pluck(:content_type)).to eq(%w[text form])

          allow(mock_agent_runner_service).to receive(:generate_response).and_return({ 'response' => 'The team knows.' })
          repeated = described_class.new(conversation, assistant, responding_to_message.id)
          repeated.executions = 1
          expect { repeated.perform_now }.not_to change(public_replies, :count)
        end

        it 'brings the form back only within its limits and not after a refusal' do
          assistant.update!(config: assistant.config.merge('reply_policy' => { 'transfer_phrases' => ['licence dispute'] }))
          ask = lambda do |text|
            message = create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :incoming,
                                       sender: conversation.contact, content: text)
            described_class.perform_now(conversation, assistant, message.id)
            public_replies.where(id: (message.id + 1)..).pluck(:content_type)
          end
          expect(ask.call('What about my licence dispute?')).to eq(%w[text form])
          expect(ask.call('Hello? The licence dispute!')).to eq(%w[text])
          expect(ask.call('Any news on the licence dispute?')).to eq(%w[text form])

          create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :incoming, sender: conversation.contact,
                           content: 'no emails please, only here in chat')
          4.times { expect(ask.call('So what about the licence dispute?')).to eq(%w[text]) }
        end
      end

      it 'asks for nothing the team already has' do
        conversation.contact.update!(name: 'Ann Miller', email: 'ann@example.com')
        described_class.perform_now(conversation, assistant, responding_to_message.id)

        expect(conversation.reload).to be_open
        expect(public_replies.pluck(:content_type)).to eq(['text'])
      end

      it 'leaves an open lead form as the only one, because it saves more than an address' do
        lead_form = Captain::Leads::FollowupFormService.new(assistant, conversation).payload
        create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :outgoing, sender: assistant, **lead_form)
        request = create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :incoming,
                                   sender: conversation.contact, content: 'Let me talk to a human, please.')
        described_class.perform_now(conversation, assistant, request.id)

        expect(conversation.reload).to be_open
        expect(public_replies.pluck(:content_type)).to eq(%w[form text])
      end

      it 'tells the shop closed in the same new language' do
        assistant.update!(config: assistant.config.merge('default_reply_locale' => 'en'))
        allow(MessageTemplates::Template::OutOfOffice).to receive(:perform_if_applicable)
        responding_to_message.update!(content: 'Buongiorno, vorrei un operatore, ho una domanda sulla garanzia della mia tenda.')
        described_class.perform_now(conversation, assistant, responding_to_message.id)

        expect(MessageTemplates::Template::OutOfOffice).to have_received(:perform_if_applicable).with(anything, locale: 'it')
      end

      it 'shows no form on a channel where the team can always answer' do
        elsewhere = create(:conversation, account: account, inbox: create(:channel_api, account: account).inbox, status: :pending)
        create(:captain_inbox, inbox: elsewhere.inbox, captain_assistant: assistant)
        elsewhere.contact.update!(email: nil)
        request = create(:message, conversation: elsewhere, account: account, inbox: elsewhere.inbox, message_type: :incoming,
                                   sender: elsewhere.contact, content: 'Let me talk to a human, please.')
        described_class.perform_now(elsewhere, assistant, request.id)

        expect(elsewhere.reload).to be_open
        expect(public_replies(elsewhere).pluck(:content_type)).to eq(['text'])
      end

      it 'follows a visitor who asks in another language than before' do
        Captain::Conversation::CustomerLocale.record(conversation.reload, responding_to_message.id - 1, 'en')
        responding_to_message.update!(content: 'Buongiorno, vorrei un operatore, ho una domanda sulla garanzia della mia tenda.')
        described_class.perform_now(conversation, assistant, responding_to_message.id)

        handoff, form = public_replies.to_a
        expect(handoff.content).to eq(I18n.t('conversations.captain.handoff', locale: :it))
        expect(form.content_attributes['contact_form_locale']).to eq('it')
        expect(conversation.reload.additional_attributes['captain_reply_locale']).to include('locale' => 'it')
      end
    end

    context 'with an explicit customer request during a paid pause' do
      before do
        account.enable_features!('captain_integration_v2')
        Captain::Conversation::AutomationGuard.new(conversation).pause!
        responding_to_message.update!(sender: conversation.contact, content: 'Quiero hablar con un agente.')
      end

      it 'hands off once without paid work, and then offers the contact form' do
        expect(Captain::Assistant::AgentRunnerService).not_to receive(:new)
        expect(Captain::Assistant::TieredLlmClient).not_to receive(:generate)
        2.times { described_class.perform_now(conversation, assistant, responding_to_message.id) }
        expect(conversation.reload).to be_open
        expect(conversation.messages.outgoing.where(private: false).order(:id).pluck(:content_type)).to eq(%w[text form])
      end

      it 'respects disabled transfer even during a pause' do
        assistant.update!(config: { 'handoff_when_offline' => 'keep', 'handoff_when_online' => 'keep' })
        expect(Captain::Assistant::AgentRunnerService).not_to receive(:new)
        described_class.perform_now(conversation, assistant, responding_to_message.id)
        expect(conversation.reload).to be_pending
        expect(conversation.messages.outgoing.where(private: false).count).to eq(1)
      end
    end

    context 'when captain_v2 is disabled' do
      before do
        allow(account).to receive(:feature_enabled?).and_return(false)
        allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(false)
        # A known contact: handoffs to a contact without name or email also post the contact form (#59).
        conversation.contact.update!(name: 'Jane Doe', email: 'jane@example.com')
      end

      it 'uses Captain::Llm::AssistantChatService' do
        expect(Captain::Llm::AssistantChatService).to receive(:new).with(assistant: assistant, conversation: conversation)
        expect(Captain::Assistant::AgentRunnerService).not_to receive(:new)

        described_class.perform_now(conversation, assistant)
        expect(conversation.messages.last.content).to eq('Hey, welcome to Captain Specs')
      end

      it 'generates and processes response' do
        described_class.perform_now(conversation, assistant)
        expect(conversation.messages.count).to eq(2)
        expect(conversation.messages.outgoing.count).to eq(1)
        expect(conversation.messages.last.content).to eq('Hey, welcome to Captain Specs')
      end

      it 'shows Captain typing while it replies' do
        allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original

        described_class.perform_now(conversation, assistant)

        [Events::Types::CONVERSATION_TYPING_ON, Events::Types::CONVERSATION_TYPING_OFF].each do |event|
          expect(Rails.configuration.dispatcher).to have_received(:dispatch)
            .with(event, anything, conversation: conversation, user: assistant, is_private: false)
        end
      end

      it 'does not emit captain lifecycle events' do
        expect(Captain::ConversationEvents).not_to receive(:response_completed)

        described_class.perform_now(conversation, assistant)
      end

      it 'keeps the default message history limited to public chat messages' do
        create(
          :message,
          conversation: conversation,
          message_type: :activity,
          content: 'Conversation was marked resolved',
          content_attributes: { activity: { type: 'conversation_status_changed', status: 'resolved' } }
        )
        create(:message, conversation: conversation, content: 'Private note', message_type: :outgoing, private: true)

        expect(mock_llm_chat_service).to receive(:generate_response).with(
          message_history: [{ content: 'Hello', role: 'user' }]
        ).and_return({ 'response' => 'Hey, welcome to Captain Specs' })

        described_class.perform_now(conversation, assistant)
      end

      it 'increments usage response' do
        described_class.perform_now(conversation, assistant)
        account.reload
        expect(account.usage_limits[:captain][:responses][:consumed]).to eq(1)
      end

      it 'does not create a captain session' do
        expect do
          described_class.perform_now(conversation, assistant)
        end.not_to change(Captain::AgentSession, :count)
      end

      it 'does not run the action classifier when the classifier feature is disabled' do
        expect(Captain::Llm::AssistantActionClassifierService).not_to receive(:new)

        described_class.perform_now(conversation, assistant)

        expect(conversation.messages.last.content).to eq('Hey, welcome to Captain Specs')
      end

      it 'does not run the false promise harness when the account setting is disabled' do
        expect(Captain::Llm::AssistantFalsePromiseService).not_to receive(:new)

        described_class.perform_now(conversation, assistant)

        expect(conversation.messages.last.content).to eq('Hey, welcome to Captain Specs')
      end

      context 'when false promise harness is enabled in account settings' do
        before do
          account.update!(settings: account.settings.merge('captain_false_promise_harness_enabled' => true))
        end

        it 'sends the original response when the detector marks it safe' do
          expect(mock_false_promise_service).to receive(:detect).with(
            message_history: [{ content: 'Hello', role: 'user' }],
            assistant_response: 'Hey, welcome to Captain Specs'
          ).and_return({
                         'decision' => 'safe',
                         'reason' => 'safe_response',
                         'model' => assistant_model
                       })

          described_class.perform_now(conversation, assistant)

          expect(conversation.reload.status).to eq('pending')
          expect(conversation.messages.outgoing.last.content).to eq('Hey, welcome to Captain Specs')
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(1)
        end

        it 'regenerates future-work promises through the V1 assistant chat service' do
          allow(mock_llm_chat_service).to receive(:generate_response)
            .and_return(
              { 'response' => 'Let me check the documentation and get back to you.' },
              { 'response' => 'Could you share the exact error message you see?' }
            )
          allow(mock_false_promise_service).to receive(:detect)
            .and_return(
              {
                'decision' => 'future_work_promise',
                'reason' => 'future_check_or_investigation',
                'model' => assistant_model
              },
              {
                'decision' => 'safe',
                'reason' => 'asks_user_to_check_or_provide_info',
                'model' => assistant_model
              }
            )

          described_class.perform_now(conversation, assistant)

          expect(conversation.reload.status).to eq('pending')
          expect(conversation.messages.outgoing.last.content).to eq('Could you share the exact error message you see?')
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(1)
          expect(mock_llm_chat_service).to have_received(:generate_response).with(
            message_history: [{ content: 'Hello', role: 'user' }]
          )
          expect(mock_llm_chat_service).to have_received(:generate_response).with(
            message_history: [
              { content: 'Hello', role: 'user' },
              { role: 'assistant', content: 'Let me check the documentation and get back to you.' }
            ],
            additional_message: Captain::Conversation::V1FalsePromiseHandler::FUTURE_PROMISE_REPAIR_INSTRUCTION
          )
        end

        it 'hands off instead of sending the unsafe draft when repair generation fails' do
          allow(mock_llm_chat_service).to receive(:generate_response)
            .and_return({ 'response' => 'Let me check and get back to you.' })
          allow(mock_llm_chat_service).to receive(:generate_response)
            .with(
              message_history: [
                { content: 'Hello', role: 'user' },
                { role: 'assistant', content: 'Let me check and get back to you.' }
              ],
              additional_message: Captain::Conversation::V1FalsePromiseHandler::FUTURE_PROMISE_REPAIR_INSTRUCTION
            ).and_raise(StandardError, 'repair timeout')
          allow(mock_false_promise_service).to receive(:detect).and_return({
                                                                             'decision' => 'future_work_promise',
                                                                             'reason' => 'future_check_or_investigation',
                                                                             'model' => assistant_model
                                                                           })

          described_class.perform_now(conversation, assistant)

          expect(conversation.reload.status).to eq('open')
          expect(conversation.messages.outgoing.last.content).to eq(I18n.t('conversations.captain.handoff'))
          expect(conversation.messages.outgoing.pluck(:content)).not_to include('Let me check and get back to you.')
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(0)
        end

        it 'hands off instead of sending an unverified repair when repair verification is inconclusive' do
          allow(mock_llm_chat_service).to receive(:generate_response)
            .and_return(
              { 'response' => 'Let me check and get back to you.' },
              { 'response' => 'Could you share the exact error message you see?' }
            )
          allow(mock_false_promise_service).to receive(:detect)
            .and_return(
              {
                'decision' => 'future_work_promise',
                'reason' => 'future_check_or_investigation',
                'model' => assistant_model
              },
              {
                'decision' => nil,
                'reason' => nil,
                'error' => 'verification timeout',
                'model' => assistant_model
              }
            )

          described_class.perform_now(conversation, assistant)

          expect(conversation.reload.status).to eq('open')
          expect(conversation.messages.outgoing.last.content).to eq(I18n.t('conversations.captain.handoff'))
          expect(conversation.messages.outgoing.pluck(:content)).not_to include('Could you share the exact error message you see?')
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(0)
        end

        it 'hands off when the regenerated response still contains a future-work promise' do
          allow(mock_llm_chat_service).to receive(:generate_response)
            .and_return(
              { 'response' => 'Let me check and get back to you.' },
              { 'response' => 'I will monitor this and update you later.' }
            )
          allow(mock_false_promise_service).to receive(:detect).and_return({
                                                                             'decision' => 'future_work_promise',
                                                                             'reason' => 'future_check_or_investigation',
                                                                             'model' => assistant_model
                                                                           })

          described_class.perform_now(conversation, assistant)

          expect(conversation.reload.status).to eq('open')
          expect(conversation.messages.outgoing.last.content).to eq(I18n.t('conversations.captain.handoff'))
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(0)
        end

        it 'skips the false promise harness when the action classifier already requested handoff' do
          allow(account).to receive(:feature_enabled?).and_return(false)
          allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(false)
          allow(account).to receive(:feature_enabled?).with('captain_v1_action_classifier').and_return(true)
          allow(mock_action_classifier_service).to receive(:classify).and_return({
                                                                                   'action' => 'handoff',
                                                                                   'action_reason' => 'explicit_human_request',
                                                                                   'model' => 'gpt-4.1'
                                                                                 })

          expect(Captain::Llm::AssistantFalsePromiseService).not_to receive(:new)

          described_class.perform_now(conversation, assistant)

          expect(conversation.reload.status).to eq('open')
          expect(conversation.messages.outgoing.last.content).to eq(I18n.t('conversations.captain.handoff'))
        end
      end

      context 'when V1 action classifier is enabled' do
        before do
          allow(account).to receive(:feature_enabled?).and_return(false)
          allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(false)
          allow(account).to receive(:feature_enabled?).with('captain_v1_action_classifier').and_return(true)
        end

        it 'keeps the conversation pending when the classifier returns continue' do
          expect(Captain::Llm::AssistantActionClassifierService).to receive(:new).with(
            assistant: assistant,
            conversation: conversation
          ).and_return(mock_action_classifier_service)
          expect(mock_action_classifier_service).to receive(:classify).with(
            message_history: [{ content: 'Hello', role: 'user' }],
            assistant_response: 'Hey, welcome to Captain Specs'
          ).and_return({
                         'action' => 'continue',
                         'action_reason' => 'general_product_question',
                         'model' => 'gpt-4.1'
                       })

          described_class.perform_now(conversation, assistant)

          expect(conversation.reload.status).to eq('pending')
          expect(conversation.messages.outgoing.last.content).to eq('Hey, welcome to Captain Specs')
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(1)
        end

        it 'hands off without incrementing response usage when the classifier returns handoff' do
          allow(mock_action_classifier_service).to receive(:classify).and_return({
                                                                                   'action' => 'handoff',
                                                                                   'action_reason' => 'explicit_human_request',
                                                                                   'model' => 'gpt-4.1'
                                                                                 })

          described_class.perform_now(conversation, assistant)

          expect(conversation.reload.status).to eq('open')
          expect(conversation.messages.outgoing.last.content).to eq(I18n.t('conversations.captain.handoff'))
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(0)
        end

        it 'skips the classifier when the legacy handoff token is returned' do
          allow(mock_llm_chat_service).to receive(:generate_response).and_return({ 'response' => 'conversation_handoff' })
          expect(Captain::Llm::AssistantActionClassifierService).not_to receive(:new)

          described_class.perform_now(conversation, assistant)

          expect(conversation.reload.status).to eq('open')
          expect(conversation.messages.outgoing.last.content).to eq(I18n.t('conversations.captain.handoff'))
        end

        it 'falls back to the assistant response when the classifier fails' do
          error = StandardError.new('classifier unavailable')
          allow(mock_action_classifier_service).to receive(:classify).and_raise(error)
          allow(ChatwootExceptionTracker).to receive(:new).and_call_original

          described_class.perform_now(conversation, assistant)

          expect(ChatwootExceptionTracker).to have_received(:new).with(error, account: account)
          expect(conversation.reload.status).to eq('pending')
          expect(conversation.messages.outgoing.last.content).to eq('Hey, welcome to Captain Specs')
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(1)
        end

        it 'falls back to the assistant response when the classifier returns an invalid action' do
          allow(mock_action_classifier_service).to receive(:classify).and_return({
                                                                                   'action' => nil,
                                                                                   'error' => 'invalid_classifier_response'
                                                                                 })

          described_class.perform_now(conversation, assistant)

          expect(conversation.reload.status).to eq('pending')
          expect(conversation.messages.outgoing.last.content).to eq('Hey, welcome to Captain Specs')
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(1)
        end

        it 'skips the classifier when the conversation is no longer pending after response generation' do
          allow(mock_llm_chat_service).to receive(:generate_response) do
            conversation.open!
            { 'response' => 'Hey, welcome to Captain Specs' }
          end

          expect(Captain::Llm::AssistantActionClassifierService).not_to receive(:new)

          described_class.perform_now(conversation, assistant)

          expect(conversation.messages.outgoing.count).to eq(0)
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(0)
        end
      end

      it 'does not send a response when the conversation is no longer pending' do
        conversation.open!

        expect(mock_llm_chat_service).not_to receive(:generate_response)
        expect do
          described_class.perform_now(conversation, assistant)
        end.not_to(change { conversation.messages.outgoing.count })
      end

      it 'sends a response when open if continue_while_waiting is enabled and not taken over' do
        assistant.update!(config: { 'continue_while_waiting' => true })
        conversation.open!

        expect(mock_llm_chat_service).to receive(:generate_response)
        expect do
          described_class.perform_now(conversation, assistant)
        end.to change { conversation.messages.outgoing.count }.by(1)
      end

      it 'does not send a response when open if human has taken over with human-active label' do
        assistant.update!(config: { 'continue_while_waiting' => true })
        conversation.open!
        conversation.update_labels(['human-active'])

        expect(mock_llm_chat_service).not_to receive(:generate_response)
        expect do
          described_class.perform_now(conversation, assistant)
        end.not_to(change { conversation.messages.outgoing.count })
      end
    end

    context 'when captain_v2 is enabled' do
      before do
        allow(account).to receive(:feature_enabled?).and_return(false)
        allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(true)
      end

      it 'replies once to a submitted Captain suggestion using the selected text' do
        selection = { 'title' => 'Shipping', 'value' => 'What shipping options are available?' }
        suggestion = create(
          :message,
          conversation: conversation,
          account: account,
          sender: assistant,
          content: 'What would you like to know?',
          content_type: :input_select,
          message_type: :outgoing,
          content_attributes: {
            'items' => [selection], 'submitted_values' => [selection], 'submit_value' => true, 'captain_suggestion_handled' => true
          }
        )

        2.times { described_class.perform_now(conversation, assistant, suggestion.id) }

        expect(mock_agent_runner_service).to have_received(:generate_response).with(
          message_history: array_including(hash_including(role: 'user', content: selection.fetch('value')))
        ).once
        expect(conversation.messages.outgoing.pluck(:content)).to eq([suggestion.content, 'Hey, welcome to Captain V2'])
      end

      context 'with message burst protection' do
        it 'passes the responding message id to the runner' do
          expect(Captain::Assistant::AgentRunnerService).to receive(:new).with(
            assistant: assistant,
            conversation: conversation,
            run_options: Captain::Assistant::AgentRunnerService::RunOptions.new(
              responding_to_message_id: responding_to_message.id
            )
          )

          described_class.perform_now(conversation, assistant, responding_to_message.id)
        end

        it 'discards a response when the runner sees a newer customer message' do
          allow(mock_agent_runner_service).to receive(:generate_response) do
            create(:message, conversation: conversation, content: 'New context', message_type: :incoming)
            { 'response' => 'Stale response', 'handoff_tool_called' => false }
          end
          allow(mock_agent_runner_service).to receive(:response_discarded?).and_return(true)

          described_class.perform_now(conversation, assistant, responding_to_message.id)

          expect(conversation.messages.outgoing.count).to eq(0)
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(0)
        end

        it 'checks freshness itself after generation' do
          allow(mock_agent_runner_service).to receive(:generate_response) do
            create(:message, conversation: conversation, content: 'New context', message_type: :incoming)
            { 'response' => 'Stale response', 'handoff_tool_called' => false }
          end
          allow(mock_agent_runner_service).to receive(:response_discarded?).and_return(false)

          described_class.perform_now(conversation, assistant, responding_to_message.id)

          expect(conversation.messages.outgoing.count).to eq(0)
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(0)
        end

        it 'does not emit a response completed event for a stale response' do
          allow(mock_agent_runner_service).to receive(:generate_response) do
            create(:message, conversation: conversation, content: 'New context', message_type: :incoming)
            { 'response' => 'Stale response', 'handoff_tool_called' => false }
          end

          expect(Captain::ConversationEvents).not_to receive(:response_completed)

          described_class.perform_now(conversation, assistant, responding_to_message.id)
        end

        it 'emits only the response failed event when generation raises after a newer message arrived' do
          allow(mock_agent_runner_service).to receive(:generate_response) do
            create(:message, conversation: conversation, content: 'New context', message_type: :incoming)
            raise StandardError, 'llm down'
          end

          expect(Captain::ConversationEvents).to receive(:response_failed)
            .with(conversation: conversation, assistant: assistant, reason: 'standard_error', at: kind_of(Time))
          expect(Captain::ConversationEvents).not_to receive(:handed_off)

          described_class.perform_now(conversation, assistant, responding_to_message.id)

          expect(conversation.messages.outgoing.count).to eq(0)
          expect(conversation.reload.status).to eq('pending')
        end

        it 'keeps the pending response fresh when an email auto reply arrives' do
          create(
            :message,
            conversation: conversation,
            message_type: :incoming,
            content_type: :incoming_email,
            content_attributes: { email: { auto_reply: true } }
          )

          described_class.perform_now(conversation, assistant, responding_to_message.id)

          expect(conversation.messages.outgoing.last.content).to eq('Hey, welcome to Captain V2')
          expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(1)
        end
      end

      it 'passes message history with resolution markers to agent runner service' do
        same_second = Time.current.change(usec: 0)
        responding_to_message.update!(created_at: same_second, updated_at: same_second)
        create(
          :message,
          conversation: conversation,
          sender: assistant,
          content: 'Earlier answer [[1](https://help.example.com/private-from-model)]',
          message_type: :outgoing,
          additional_attributes: {
            Captain::Assistant::ResponseParts::MESSAGE_ATTRIBUTE_KEY => [
              { 'text' => 'Earlier answer', 'citation_indexes' => [1] }
            ]
          },
          created_at: same_second,
          updated_at: same_second
        )
        create(
          :message,
          conversation: conversation,
          message_type: :activity,
          content: 'Conversation was marked resolved by Alice',
          content_attributes: { activity: { type: 'conversation_status_changed', status: 'resolved' } },
          created_at: same_second,
          updated_at: same_second
        )
        create(:message, conversation: conversation, message_type: :activity, content: 'Assigned to agent', created_at: same_second,
                         updated_at: same_second)
        create(:message, conversation: conversation, content: 'Fresh question', message_type: :incoming, created_at: same_second,
                         updated_at: same_second)

        expected_messages = [
          { content: 'Hello', role: 'user' },
          { content: 'Earlier answer', role: 'assistant' },
          {
            content: Captain::Conversation::MessageHistoryBuilderService::RESOLUTION_MARKER,
            role: 'assistant'
          },
          { content: 'Fresh question', role: 'user' }
        ]

        expect(mock_agent_runner_service).to receive(:generate_response).with(
          message_history: expected_messages
        )

        described_class.perform_now(conversation, assistant)
      end

      it 'does not restore deleted Captain response parts into message history' do
        deleted_content = I18n.t('conversations.messages.deleted')
        create(
          :message,
          conversation: conversation,
          sender: assistant,
          content: deleted_content,
          content_attributes: { deleted: true },
          message_type: :outgoing,
          additional_attributes: {
            Captain::Assistant::ResponseParts::MESSAGE_ATTRIBUTE_KEY => [
              { 'text' => 'Sensitive deleted answer', 'citation_indexes' => [] }
            ]
          }
        )

        expect(mock_agent_runner_service).to receive(:generate_response).with(
          message_history: [
            { content: 'Hello', role: 'user' },
            { content: deleted_content, role: 'assistant' }
          ]
        )

        described_class.perform_now(conversation, assistant)
      end

      it 'generates and processes response' do
        described_class.perform_now(conversation, assistant)
        expect(conversation.messages.count).to eq(2)
        expect(conversation.messages.outgoing.count).to eq(1)
        expect(conversation.messages.last.content).to eq('Hey, welcome to Captain V2')
        expect(
          conversation.messages.last.additional_attributes[Captain::Assistant::ResponseParts::MESSAGE_ATTRIBUTE_KEY]
        ).to eq(v2_response_parts)
      end

      it 'increments usage response' do
        described_class.perform_now(conversation, assistant)
        account.reload
        expect(account.usage_limits[:captain][:responses][:consumed]).to eq(1)
      end

      it 'posts the follow-up question as its own message after the answer' do
        parts = [{ 'text' => 'You can pause a plan for up to three months. Which plan are you on?', 'citation_indexes' => [] }]
        allow(mock_agent_runner_service).to receive(:generate_response).and_return({ 'response_parts' => parts })

        described_class.perform_now(conversation, assistant)

        expect(conversation.messages.outgoing.order(:id).pluck(:content))
          .to eq(['You can pause a plan for up to three months.', 'Which plan are you on?'])
      end

      it 'stamps the widget reply for attention and schedules no check-in message' do
        expect do
          described_class.perform_now(conversation, assistant)
        end.not_to have_enqueued_job(Captain::Conversation::CheckInJob)

        expect(conversation.messages.outgoing.last.additional_attributes)
          .to include('captain_attention_intent' => 'answer_complete', 'captain_reply_final' => true)
      end

      context 'with suggested replies' do
        before do
          assistant.config['suggested_replies'] = true
          assistant.config['max_suggested_replies'] = 3
          assistant.save!
        end

        it 'creates an input_select message when suggestions are present and eligible' do
          allow(mock_agent_runner_service).to receive(:generate_response).and_return({
                                                                                       'response_parts' => v2_response_parts,
                                                                                       'response' => 'Hey, welcome to Captain V2',
                                                                                       'suggested_replies' => ['Track order', 'Return item']
                                                                                     })

          described_class.perform_now(conversation, assistant)

          last_message = conversation.messages.last
          expect(last_message.content_type).to eq('input_select')
          expect(last_message.content_attributes['items']).to eq([
                                                                   { 'title' => 'Track order', 'value' => 'Track order' },
                                                                   { 'title' => 'Return item', 'value' => 'Return item' }
                                                                 ])
        end

        it 'keeps suggestion buttons when the response contains markdown links' do
          assistant.update!(config: assistant.config.merge('link_allowlist' => ['https://example.com']))
          link_parts = [{ 'text' => 'Check our [guide](https://example.com)', 'citation_indexes' => [] }]
          allow(mock_agent_runner_service).to receive(:generate_response).and_return({
                                                                                       'response_parts' => link_parts,
                                                                                       'response' => 'Check our [guide](https://example.com)',
                                                                                       'suggested_replies' => ['Track order']
                                                                                     })

          described_class.perform_now(conversation, assistant)

          last_message = conversation.messages.last
          expect(last_message.content).to eq('Check our [guide](https://example.com)')
          expect(last_message.content_type).to eq('input_select')
        end

        it 'preserves suggestion buttons when response contains cards' do
          allow(mock_agent_runner_service).to receive(:generate_response).and_return({
                                                                                       'response_parts' => v2_response_parts,
                                                                                       'response' => 'Hey, welcome to Captain V2',
                                                                                       'cards' => [{ 'title' => 'Product 1' }],
                                                                                       'suggested_replies' => ['Track order']
                                                                                     })

          described_class.perform_now(conversation, assistant)

          last_message = conversation.messages.last
          expect(last_message.content_type).to eq('input_select')
          expect(last_message.content_attributes['items']).to include(
            hash_including('title' => 'Track order', 'value' => 'Track order')
          )
        end

        it 'falls back to text message when the answer promises a handoff' do
          allow(mock_agent_runner_service).to receive(:generate_response).and_return({
                                                                                       'response_parts' => v2_response_parts,
                                                                                       'response' => 'Hey, welcome to Captain V2',
                                                                                       'handoff_requested' => true,
                                                                                       'suggested_replies' => ['Track order']
                                                                                     })

          described_class.perform_now(conversation, assistant)

          expect(conversation.messages.outgoing.find_by(content: 'Hey, welcome to Captain V2').content_type).to eq('text')
        end

        it 'falls back to text message while the conversation waits for a human' do
          assistant.update!(config: assistant.config.merge('continue_while_waiting' => true))
          conversation.open!
          allow(mock_agent_runner_service).to receive(:generate_response).and_return({
                                                                                       'response_parts' => v2_response_parts,
                                                                                       'response' => 'Hey, welcome to Captain V2',
                                                                                       'suggested_replies' => ['Track order']
                                                                                     })

          described_class.perform_now(conversation, assistant)

          expect(conversation.messages.outgoing.last.content_type).to eq('text')
        end

        it 'includes customer selection from input_select in previous message history' do
          create(
            :message,
            conversation: conversation,
            sender: assistant,
            content_type: :input_select,
            message_type: :outgoing,
            content: 'Choose an option',
            content_attributes: {
              'items' => [{ 'title' => 'Track order', 'value' => 'Track order' }],
              'submitted_values' => [{ 'title' => 'Track order', 'value' => 'Track order' }]
            }
          )

          expect(mock_agent_runner_service).to receive(:generate_response).with(
            message_history: array_including(
              { role: 'assistant', content: 'Choose an option' },
              { role: 'user', content: 'Track order' }
            )
          ).and_return({
                         'response_parts' => v2_response_parts,
                         'response' => 'Hey, welcome to Captain V2'
                       })

          described_class.perform_now(conversation, assistant)
        end
      end

      context 'with structured citations' do
        before do
          allow(Resolv).to receive(:getaddresses).and_return(['93.184.216.34'])

          first_document = create(:captain_document, account: account, assistant: assistant, status: :available, external_link: 'https://help.example.com/password')
          second_document = create(:captain_document, account: account, assistant: assistant, status: :available, external_link: 'https://help.example.com/email')
          run_result = Agents::RunResult.new(
            output: { 'response_parts' => v2_response_parts, 'reasoning' => 'Used the FAQ results' },
            context: {
              state: {
                Captain::Assistant::CITATION_SOURCES_STATE_KEY => {
                  1 => first_document.id,
                  2 => second_document.id
                }
              }
            }
          )
          allow(mock_agent_runner_service).to receive(:last_run_result).and_return(run_result)
          # Citation links go through the link allowlist like any other link in a reply.
          assistant.update!(config: assistant.config.merge('feature_citation' => true, 'link_allowlist' => ['https://help.example.com']))
        end

        it 'keeps useful inline links without a reference footer when source cards are off' do
          assistant.update!(config: assistant.config.merge('feature_citation' => false))
          v2_response_parts.first['citation_indexes'] = [1]
          v2_response_parts.first['text'] = 'Read the [password guide](https://help.example.com/password).'

          described_class.perform_now(conversation, assistant)

          message = conversation.messages.outgoing.last
          expect(message.content).to eq('Read the [password guide](https://help.example.com/password).')
          expect(message.content_attributes).not_to have_key('captain_sources')
        end

        it 'renders one cited document from the trusted run mapping' do
          v2_response_parts.first['citation_indexes'] = [1]

          described_class.perform_now(conversation, assistant)

          message = conversation.messages.outgoing.last
          expect(message.content).to eq('Hey, welcome to Captain V2')
          expect(message.content_attributes['captain_sources']).to eq([{ 'title' => 'Password', 'url' => 'https://help.example.com/password' }])
          cited_document_id = mock_agent_runner_service.last_run_result.context[:state][Captain::Assistant::CITATION_SOURCES_STATE_KEY][1]
          expect(Captain::AgentSession.last.cited_document_ids).to eq([cited_document_id])
        end

        it 'encodes Markdown delimiters in citation URLs' do
          document = create(
            :captain_document,
            assistant: assistant,
            account: account, status: :available,
            external_link: 'https://help.example.com/guides/reset_(new)'
          )
          citation_sources = mock_agent_runner_service.last_run_result.context[:state][Captain::Assistant::CITATION_SOURCES_STATE_KEY]
          citation_sources[3] = document.id
          v2_response_parts.first['citation_indexes'] = [3]
          # Email keeps the sources as markdown links in the text.
          inbox.update!(channel: create(:channel_email, account: account))

          described_class.perform_now(conversation, assistant)

          content = conversation.messages.outgoing.last.content
          expect(content).to eq("Hey, welcome to Captain V2\n\n→ [Reset (new)](https://help.example.com/guides/reset_%28new%29)")
          expect(ChatwootMarkdownRenderer.new(content).render_message.to_s).to include(
            '<a href="https://help.example.com/guides/reset_%28new%29">Reset (new)</a>'
          )
        end

        it 'puts the source links on their own line after a closing code fence' do
          v2_response_parts.replace(
            [
              { 'text' => "```ruby\nputs 'hello'\n```", 'citation_indexes' => [1] },
              { 'text' => 'Continue with the next step.', 'citation_indexes' => [2] }
            ]
          )
          inbox.update!(channel: create(:channel_email, account: account))

          described_class.perform_now(conversation, assistant)

          content = conversation.messages.outgoing.last.content
          expect(content).to eq(
            "```ruby\nputs 'hello'\n```\n\nContinue with the next step.\n\n" \
            "→ [Password](https://help.example.com/password)\n→ [Email](https://help.example.com/email)"
          )

          rendered_content = ChatwootMarkdownRenderer.new(content).render_message.to_s
          expect(rendered_content).to include('<a href="https://help.example.com/password">Password</a>')
          expect(rendered_content).to include('<p>Continue with the next step.')
        end

        it 'preserves response part order and lists sources by first citation' do
          v2_response_parts.replace(
            [
              { 'text' => 'Email changes are in settings.', 'citation_indexes' => [2] },
              { 'text' => 'Password resets use the reset link.', 'citation_indexes' => [1] }
            ]
          )

          described_class.perform_now(conversation, assistant)

          message = conversation.messages.outgoing.last
          expect(message.content).to eq("Email changes are in settings.\n\nPassword resets use the reset link.")
          expect(message.content_attributes['captain_sources'].pluck('title')).to eq(%w[Email Password])
        end

        it 'names a source by the title its search recorded' do
          state = mock_agent_runner_service.last_run_result.context[:state]
          reference = state[Captain::Assistant::CITATION_SOURCES_STATE_KEY][1]
          state[Captain::Assistant::CITATION_DETAILS_STATE_KEY] = { reference => { title: 'Reset your password' } }
          v2_response_parts.first['citation_indexes'] = [1]

          described_class.perform_now(conversation, assistant)

          expect(conversation.messages.outgoing.last.content_attributes['captain_sources'].first['title']).to eq('Reset your password')
        end

        it 'lists a source once when a response cites it more than once' do
          v2_response_parts.replace(
            [
              { 'text' => 'Use the reset link.', 'citation_indexes' => [1, 1] },
              { 'text' => 'The same page has the next steps.', 'citation_indexes' => [1] }
            ]
          )

          described_class.perform_now(conversation, assistant)

          expect(conversation.messages.outgoing.last.content_attributes['captain_sources'].size).to eq(1)
        end

        it 'ignores unknown indexes and non-numeric citation values' do
          v2_response_parts.first['citation_indexes'] = [99, 'https://model.example/source']

          described_class.perform_now(conversation, assistant)

          expect(conversation.messages.outgoing.last.content).to eq('Hey, welcome to Captain V2')
        end

        it 'renders a wrong but valid index only through its trusted source mapping' do
          v2_response_parts.first['citation_indexes'] = [2, 'https://model.example/source']

          described_class.perform_now(conversation, assistant)

          message = conversation.messages.outgoing.last
          expect(message.content_attributes['captain_sources']).to eq([{ 'title' => 'Email', 'url' => 'https://help.example.com/email' }])
          expect(message.content).not_to include('model.example')
        end

        it 'does not render mapped PDF or non-public sources' do
          pdf_document = create(
            :captain_document,
            assistant: assistant,
            external_link: 'https://storage.example.com/private-file.pdf?token=secret'
          )
          citation_sources = mock_agent_runner_service.last_run_result.context[:state][Captain::Assistant::CITATION_SOURCES_STATE_KEY]
          citation_sources[3] = pdf_document.id
          citation_sources[4] = 0
          v2_response_parts.first['citation_indexes'] = [3, 4]

          described_class.perform_now(conversation, assistant)

          expect(conversation.messages.outgoing.last.content).to eq('Hey, welcome to Captain V2')
        end

        it 'joins valid markdown parts and drops blank or invalid parts' do
          v2_response_parts.replace(
            [
              { 'text' => "  **Steps**\n\n- Open settings  ", 'citation_indexes' => [] },
              { 'text' => '   ', 'citation_indexes' => [1] },
              'invalid',
              { 'text' => 'Save the change.', 'citation_indexes' => ['1'] }
            ]
          )

          described_class.perform_now(conversation, assistant)

          message = conversation.messages.outgoing.last
          expect(message.content).to eq("**Steps**\n\n- Open settings\n\nSave the change.")
          expect(message.additional_attributes[Captain::Assistant::ResponseParts::MESSAGE_ATTRIBUTE_KEY]).to eq(
            [
              { 'text' => "**Steps**\n\n- Open settings", 'citation_indexes' => [] },
              { 'text' => 'Save the change.', 'citation_indexes' => [] }
            ]
          )
        end
      end

      context 'with product cards' do
        let(:t40_product) do
          {
            'handle' => 'agras-t40',
            'title' => 'DJI Agras T40',
            'price' => '19999.00',
            'product_url' => 'https://example-store.myshopify.com/products/agras-t40',
            'image_url' => 'https://cdn.shopify.com/t40.jpg',
            'description' => 'Flagship agricultural spraying drone.'
          }
        end
        let(:no_img_product) do
          {
            'handle' => 'no-img-item',
            'title' => 'Drone Battery Charger',
            'price' => '599.00',
            'product_url' => 'https://example-store.myshopify.com/products/no-img-item',
            'image_url' => nil,
            'description' => 'Fast charger.'
          }
        end
        let(:product_cards_run_result) do
          Agents::RunResult.new(
            output: {
              'response_parts' => [{ 'text' => 'Check out https://example-store.myshopify.com/products/agras-t40 for details.',
                                     'citation_indexes' => [] }],
              'response' => 'Check out https://example-store.myshopify.com/products/agras-t40 for details.',
              'product_handles' => %w[agras-t40 no-img-item unrelated-handle],
              'suggested_replies' => ['Track order']
            },
            context: {
              state: {
                Captain::Assistant::PRODUCT_HANDLES_STATE_KEY => Set.new(%w[agras-t40 no-img-item]),
                Captain::Assistant::PRODUCT_CACHE_STATE_KEY => {
                  'agras-t40' => t40_product,
                  'no-img-item' => no_img_product
                }
              }
            }
          )
        end

        before do
          assistant.update!(config: assistant.config.merge('product_cards' => true, 'suggested_replies' => true, 'max_suggested_replies' => 3,
                                                           'link_allowlist' => ['https://example-store.myshopify.com'],
                                                           'image_allowlist' => ['https://cdn.shopify.com']))
          allow(mock_agent_runner_service).to receive(:last_run_result).and_return(product_cards_run_result)
          allow(mock_agent_runner_service).to receive(:generate_response).and_return(product_cards_run_result.output)
        end

        it 'posts cards for products with images and suppresses suggestion buttons' do
          described_class.perform_now(conversation, assistant)

          primary_msg = conversation.messages.outgoing.first
          cards_msg = conversation.messages.find_by(content_type: 'cards')

          expect(primary_msg.content_type).to eq('text')
          expect(primary_msg.content).not_to include('https://example-store.myshopify.com/products/agras-t40')
          expect(cards_msg).to be_present
          expect(cards_msg.content_attributes['items'].size).to eq(1)
          expect(cards_msg.content_attributes['items'].first['media_url']).to eq('https://cdn.shopify.com/t40.jpg')
        end

        it 'posts articles for products without images' do
          described_class.perform_now(conversation, assistant)

          article_msg = conversation.messages.find_by(content_type: 'article')

          expect(article_msg).to be_present
          expect(article_msg.content_attributes['items'].size).to eq(1)
          expect(article_msg.content_attributes['items'].first['link']).to eq('https://example-store.myshopify.com/products/no-img-item')
        end

        it 'does not post cards or articles when product_cards is disabled' do
          assistant.update!(config: assistant.config.merge('product_cards' => false))

          expect do
            described_class.perform_now(conversation, assistant)
          end.to change { conversation.messages.count }.by(1)

          expect(conversation.messages.where(content_type: %w[cards article])).to be_empty
        end
      end

      it 'emits a response completed event' do
        expect(Captain::ConversationEvents).to receive(:response_completed)
          .with(conversation: conversation, assistant: assistant, message: kind_of(Message), at: kind_of(Time))

        described_class.perform_now(conversation, assistant)
      end

      it 'emits response failed and generation failure handoff events when the runner returns an error response' do
        allow(mock_agent_runner_service).to receive(:generate_response).and_return(
          { 'response' => 'conversation_handoff', 'reasoning' => 'Error occurred: llm down', 'error' => true,
            'error_reason' => 'standard_error', 'handoff_tool_called' => false }
        )

        expect(Captain::ConversationEvents).to receive(:response_failed)
          .with(conversation: conversation, assistant: assistant, reason: 'standard_error', at: kind_of(Time))
        expect(Captain::ConversationEvents).to receive(:handed_off)
          .with(conversation: conversation, assistant: assistant, source: 'generation_failure', reason_category: :tool_failure, at: kind_of(Time))

        described_class.perform_now(conversation, assistant)
      end

      it 'does not post the handoff token or count usage when the runner errors while waiting for a human' do
        assistant.update!(config: { 'continue_while_waiting' => true })
        conversation.open!
        allow(mock_agent_runner_service).to receive(:generate_response).and_return(
          { 'response' => 'conversation_handoff', 'reasoning' => 'Error occurred: llm down', 'error' => true,
            'error_reason' => 'standard_error', 'handoff_tool_called' => false }
        )

        described_class.perform_now(conversation, assistant)

        expect(conversation.messages.outgoing.where(content: 'conversation_handoff')).to be_empty
        expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(0)
      end

      it 'emits response failed and generation failure handoff events when generation raises' do
        allow(mock_agent_runner_service).to receive(:generate_response).and_raise(StandardError, 'llm down')

        expect(Captain::ConversationEvents).to receive(:response_failed)
          .with(conversation: conversation, assistant: assistant, reason: 'standard_error', at: kind_of(Time))
        expect(Captain::ConversationEvents).to receive(:handed_off)
          .with(conversation: conversation, assistant: assistant, source: 'generation_failure', reason_category: :tool_failure, at: kind_of(Time))

        described_class.perform_now(conversation, assistant)
      end
    end

    context 'when captain_v2 handoff tool fires during agent execution' do
      before do
        allow(account).to receive(:feature_enabled?).and_return(false)
        allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(true)
        allow(mock_agent_runner_service).to receive(:handoff_completed?).and_return(true)
        conversation.contact.update!(name: 'Jane Doe')
      end

      it 'remembers the scenario that handed off, whose steps may say when to write again' do
        allow(mock_agent_runner_service).to receive(:generate_response) do
          conversation.update!(status: :open)
          { 'response_parts' => [{ 'text' => 'A colleague will continue here.', 'citation_indexes' => [] }],
            'response' => 'A colleague will continue here.', 'handoff_tool_called' => true, 'agent_name' => 'scenario_7_quote_agent' }
        end

        described_class.perform_now(conversation, assistant)

        attributes = conversation.messages.outgoing.where(private: false).first.additional_attributes
        expect(attributes).to include('captain_scenario_agent' => 'scenario_7_quote_agent')
        expect(attributes['agent_name']).to be_blank
      end

      it 'posts the delivered answer without the generic handoff line' do
        handoff_answer = 'A colleague will confirm availability in this chat.'
        allow(mock_agent_runner_service).to receive(:generate_response) do
          conversation.update!(status: :open)
          { 'response_parts' => [{ 'text' => handoff_answer, 'citation_indexes' => [] }], 'response' => handoff_answer,
            'handoff_tool_called' => true }
        end

        described_class.perform_now(conversation, assistant)

        expect(conversation.messages.outgoing.where(private: false).pluck(:content)).to eq([handoff_answer])
      end

      it 'creates a public handoff message after the generated response is discarded' do
        allow(mock_agent_runner_service).to receive(:response_discarded?).and_return(true)
        allow(mock_agent_runner_service).to receive(:generate_response) do
          conversation.update!(status: :open)
          { 'response' => 'Let me connect you', 'handoff_tool_called' => true }
        end

        described_class.perform_now(conversation, assistant)

        public_messages = conversation.messages.outgoing.where(private: false)
        expect(public_messages.count).to eq(1)
        expect(public_messages.last.content).to eq(I18n.t('conversations.captain.handoff'))
      end

      it 'does not call bot_handoff! again when conversation is already open' do
        allow(mock_agent_runner_service).to receive(:generate_response) do
          conversation.update!(status: :open)
          { 'response' => 'Let me connect you', 'handoff_tool_called' => true }
        end

        expect(conversation).not_to receive(:bot_handoff!)

        described_class.perform_now(conversation, assistant)
      end

      it 'does not create a duplicate out of office message' do
        allow(mock_agent_runner_service).to receive(:generate_response) do
          conversation.update!(status: :open)
          { 'response' => 'Let me connect you', 'handoff_tool_called' => true }
        end

        described_class.perform_now(conversation, assistant)

        expect(conversation.messages.template.count).to eq(0)
      end

      it 'preserves waiting_since when HandoffTool already called bot_handoff!' do
        original_waiting_since = 5.minutes.ago
        conversation.update!(waiting_since: original_waiting_since)

        allow(mock_agent_runner_service).to receive(:generate_response) do
          conversation.update!(status: :open, waiting_since: original_waiting_since)
          { 'response' => 'Let me connect you', 'handoff_tool_called' => true }
        end

        described_class.perform_now(conversation, assistant)

        expect(conversation.reload.waiting_since).to be_within(1.second).of(original_waiting_since)
      end

      it 'does not hand off when handoff_tool_called is false' do
        allow(mock_agent_runner_service).to receive(:handoff_completed?).and_return(false)
        allow(mock_agent_runner_service).to receive(:generate_response).and_return({
                                                                                     'response' => 'Hi! How can I help you?',
                                                                                     'handoff_tool_called' => false
                                                                                   })

        described_class.perform_now(conversation, assistant)

        expect(conversation.messages.outgoing.count).to eq(1)
        expect(conversation.messages.last.content).to eq('Hi! How can I help you?')
        expect(conversation.reload.status).to eq('pending')
      end

      it 'falls back to a full V1 handoff when HandoffTool fired but failed to commit' do
        allow(mock_agent_runner_service).to receive(:handoff_completed?).and_return(false)
        allow(mock_agent_runner_service).to receive(:generate_response).and_return({
                                                                                     'response' => 'I tried to hand off',
                                                                                     'handoff_tool_called' => true
                                                                                   })
        expect(Captain::ConversationEvents).to receive(:handed_off)
          .with(conversation: conversation, assistant: assistant, source: 'tool', reason_category: :tool_failure, at: kind_of(Time))

        described_class.perform_now(conversation, assistant)

        conversation.reload
        expect(conversation.status).to eq('open')
        public_messages = conversation.messages.outgoing.where(private: false)
        expect(public_messages.count).to eq(1)
        expect(public_messages.last.content).to eq(I18n.t('conversations.captain.handoff'))
      end
    end

    context 'when the captain_v2 answer declares a handoff without the handoff tool' do
      let(:handoff_answer) { 'I could not verify a battery for that model. A colleague will continue here.' }

      before do
        allow(account).to receive(:feature_enabled?).and_return(false)
        allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(true)
        allow(mock_agent_runner_service).to receive(:generate_response).and_return({
                                                                                     'response_parts' => [{ 'text' => handoff_answer,
                                                                                                            'citation_indexes' => [] }],
                                                                                     'response' => handoff_answer,
                                                                                     'handoff_requested' => true,
                                                                                     'handoff_tool_called' => false
                                                                                   })
        allow(Captain::Conversation::HandoffNoteService).to receive(:new)
          .and_return(instance_double(Captain::Conversation::HandoffNoteService, generate_note_content: 'Note', post_note!: nil))
      end

      it 'delivers the answer, hands off and offers the contact form' do
        expect(Captain::ConversationEvents).to receive(:handed_off)
          .with(conversation: conversation, assistant: assistant, source: 'declared', reason_category: nil, at: kind_of(Time))

        described_class.perform_now(conversation, assistant)

        conversation.reload
        expect(conversation.status).to eq('open')
        expect(conversation.label_list).to include('needs-human')
        expect(conversation.messages.outgoing.where(private: false).order(:id).pluck(:content))
          .to eq([handoff_answer, Captain::Conversation::ContactCaptureService::FORM_TEXT])
        expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(0)
      end

      it 'only answers while the team is offline and the assistant keeps conversations then' do
        assistant.update!(config: assistant.config.merge('handoff_when_offline' => 'keep'))

        described_class.perform_now(conversation, assistant)

        conversation.reload
        expect(conversation.status).to eq('pending')
        expect(conversation.label_list).not_to include('needs-human')
        expect(conversation.messages.outgoing.where(private: false).pluck(:content)).to eq([I18n.t('conversations.captain.no_handoff')])
      end

      it 'sends the no-handoff message when the kept answer is empty' do
        assistant.update!(config: assistant.config.merge('handoff_when_offline' => 'keep', 'no_handoff_message' => 'Leave your email.'))
        allow(mock_agent_runner_service).to receive(:generate_response).and_return({ 'response' => '', 'response_parts' => [] })

        described_class.perform_now(conversation, assistant, responding_to_message.id)

        expect(conversation.reload.status).to eq('pending')
        expect(conversation.messages.outgoing.where(private: false).last.content).to eq('Leave your email.')
      end

      it 'shows the form in the language of the answer and remembers it for what comes later' do
        conversation.contact.update!(email: nil)
        run_result = Agents::RunResult.new(output: {}, usage: nil, context: { state: { customer_reply_locale: 'it' } })
        allow(mock_agent_runner_service).to receive(:last_run_result).and_return(run_result)
        described_class.perform_now(conversation, assistant, responding_to_message.id)

        form = conversation.messages.find_by(content_type: :form)
        expect(form.content_attributes).to include('contact_form_locale' => 'it', 'button_label' => 'Invia')
        later = Captain::Conversation::CustomerLocale.resolve(conversation: conversation.reload, assistant: assistant)
        expect(later).to eq('it')
      end

      it 'lets the contact form of a handoff be followed, but not when the assistant could not answer at all' do
        conversation.contact.update!(email: nil)
        described_class.perform_now(conversation, assistant)
        form = conversation.messages.find_by(content_type: :form)
        expect(form.additional_attributes).to include('captain_attention_intent' => 'answer_complete', 'captain_reply_final' => true)

        outcomes = [-> { { 'response' => 'conversation_handoff' } }, -> { { 'response' => '', 'response_parts' => [] } }, -> { raise 'timeout' }]
        outcomes.each do |outcome|
          failed = create(:conversation, account: account, inbox: inbox, status: :pending)
          failed.contact.update!(email: nil)
          create(:message, conversation: failed, account: account, inbox: inbox, message_type: :incoming, content: 'Hello?')
          allow(mock_agent_runner_service).to receive(:generate_response) { outcome.call }
          described_class.perform_now(failed, assistant)
          expect(failed.messages.find_by(content_type: :form).additional_attributes).not_to have_key('captain_attention_intent')
        end
      end

      it 'only answers when a handoff is already waiting for a human' do
        assistant.update!(config: assistant.config.merge('continue_while_waiting' => true))
        conversation.update!(status: :open)

        described_class.perform_now(conversation, assistant)

        expect(conversation.messages.outgoing.where(private: false).pluck(:content)).to eq([handoff_answer])
        expect(conversation.reload.label_list).not_to include('needs-human')
      end

      context 'with a website visitor who waits for a colleague and left no address' do
        let(:question) { 'Is it for two people or a family?' }
        let(:reply) do
          { 'response_parts' => [{ 'text' => 'The team can send you a price for Kosovo by email.', 'citation_indexes' => [] }],
            'response' => 'The team can send you a price for Kosovo by email.', 'handoff_requested' => false,
            'if_quiet' => { 'text' => question, 'wait' => 'usual' } }
        end

        before do
          assistant.update!(config: assistant.config.merge('continue_while_waiting' => true))
          conversation.update!(status: :open)
          conversation.contact.update!(email: nil)
        end

        def last_reply = conversation.messages.outgoing.where(private: false).reorder(:id).last

        it 'shows the contact form below a reply that needs the team' do
          allow(mock_agent_runner_service).to receive(:generate_response).and_return(reply.merge('show_contact_form' => true))
          described_class.perform_now(conversation, assistant)

          expect(last_reply).to be_form
          expect(last_reply.additional_attributes).to include('captain_attention_intent' => 'answer_complete')
          expect(conversation.messages.where(content_type: :text).outgoing.last.additional_attributes).not_to have_key('captain_if_quiet')
        end

        it 'lets the form be followed, but not after a goodbye' do
          goodbye = reply.merge('show_contact_form' => true, 'if_quiet' => { 'stay_silent' => true, 'text' => question, 'wait' => 'usual' })
          allow(mock_agent_runner_service).to receive(:generate_response).and_return(goodbye)
          described_class.perform_now(conversation, assistant)

          expect(last_reply).to be_form
          expect(last_reply.additional_attributes).not_to have_key('captain_attention_intent')
        end

        it 'shows no form below the sentence that replaces a reply' do
          replaced = reply.merge('handoff_requested' => true, 'reply_replaced' => true)
          allow(mock_agent_runner_service).to receive(:generate_response).and_return(replaced)
          described_class.perform_now(conversation, assistant)

          expect(last_reply).to be_text
        end

        it 'keeps the follow-up of any other reply' do
          allow(mock_agent_runner_service).to receive(:generate_response).and_return(reply.merge('show_contact_form' => false))
          described_class.perform_now(conversation, assistant)

          expect(last_reply).to be_text
          expect(last_reply.additional_attributes['captain_if_quiet']).to include('text' => question)
        end
      end
    end

    context 'when the captain_v2 answer promises a colleague without declaring the handoff' do
      # The reply eval's R08: the action model wrote that a colleague will reply but left handoff_requested false.
      let(:promise) { "I can't issue refunds. A billing colleague will reply to you here." }

      before do
        allow(account).to receive(:feature_enabled?).and_return(false)
        allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(true)
        allow(mock_agent_runner_service).to receive(:generate_response)
          .and_return({ 'response_parts' => [{ 'text' => promise, 'citation_indexes' => [] }], 'response' => promise, 'handoff_requested' => false })
        allow(Captain::Conversation::HandoffNoteService).to receive(:new)
          .and_return(instance_double(Captain::Conversation::HandoffNoteService, generate_note_content: 'Note', post_note!: nil))
      end

      it 'hands off so the promise is kept' do
        expect(Captain::ConversationEvents).to receive(:handed_off)
          .with(conversation: conversation, assistant: assistant, source: 'declared', reason_category: nil, at: kind_of(Time))

        described_class.perform_now(conversation, assistant)

        expect(conversation.reload.status).to eq('open')
        expect(conversation.messages.outgoing.where(private: false).order(:id).first.content).to eq(promise)
      end
    end

    context 'when captain_v2 handoff safety net triggers' do
      let(:dead_end_answer) { 'I cannot find that product in our catalog.' }

      before do
        allow(account).to receive(:feature_enabled?).and_return(false)
        allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(true)
        assistant.update!(config: assistant.config.merge('handoff_safety_net' => true, 'continue_while_waiting' => true))
        allow(mock_agent_runner_service).to receive(:generate_response).and_return({
                                                                                     'response_parts' => [{ 'text' => dead_end_answer,
                                                                                                            'citation_indexes' => [] }],
                                                                                     'response' => dead_end_answer,
                                                                                     'handoff_requested' => false,
                                                                                     'handoff_tool_called' => false
                                                                                   })
        allow(Captain::Conversation::HandoffNoteService).to receive(:new)
          .and_return(instance_double(Captain::Conversation::HandoffNoteService, generate_note_content: 'Note', post_note!: nil))
      end

      it 'hands off once and a second message while open does not hand off again' do
        expect(Captain::ConversationEvents).to receive(:handed_off)
          .with(conversation: conversation, assistant: assistant, source: 'safety_net', reason_category: nil, at: kind_of(Time))
          .once

        described_class.perform_now(conversation, assistant, responding_to_message.id)

        conversation.reload
        expect(conversation.status).to eq('open')
        expect(conversation.label_list).to include('needs-human')
        expect(conversation.messages.outgoing.where(private: false).first.content).to eq(dead_end_answer)

        # Second message arrives while open
        second_message = create(:message, conversation: conversation, content: 'Can you check again?', message_type: :incoming)
        described_class.perform_now(conversation, assistant, second_message.id)

        expect(conversation.reload.status).to eq('open')
      end
    end

    context 'when captain_v2 formatted reply is blank' do
      before do
        allow(account).to receive(:feature_enabled?).and_return(false)
        allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(true)
        allow(mock_agent_runner_service).to receive(:handoff_completed?).and_return(false)
        allow(mock_agent_runner_service).to receive(:response_discarded?).and_return(false)
        conversation.contact.update!(name: 'Jane Doe', email: 'jane@example.com')
      end

      it 'replies with catalog empty fallback when every product search returned nothing' do
        run_context = {
          state: {
            Captain::Assistant::PRODUCT_SEARCH_STATS_STATE_KEY => { searches: 1, results: 0 }
          }
        }
        run_result = Agents::RunResult.new(output: {}, usage: nil, context: run_context)
        allow(mock_agent_runner_service).to receive(:last_run_result).and_return(run_result)
        allow(mock_agent_runner_service).to receive(:generate_response).and_return(
          {
            'response' => '',
            'response_parts' => []
          }
        )

        described_class.perform_now(conversation, assistant, responding_to_message.id)

        expect(conversation.messages.outgoing.where(private: false).last.content)
          .to eq(I18n.t('conversations.captain.empty_response_catalog_empty'))
        expect(conversation.reload.status).to eq('pending')
      end

      it 'replies asking for explanation when customer message has attachments' do
        responding_to_message.attachments.create!(account: account, file_type: :image, external_url: 'https://example.com/item.jpg')
        allow(mock_agent_runner_service).to receive(:generate_response).and_return(
          {
            'response' => '',
            'response_parts' => []
          }
        )

        described_class.perform_now(conversation, assistant, responding_to_message.id)

        expect(conversation.messages.outgoing.where(private: false).last.content)
          .to eq(I18n.t('conversations.captain.empty_response_attachments'))
        expect(conversation.reload.status).to eq('pending')
      end

      it 'replies with rephrase prompt when model returned an answer but nothing usable is left' do
        allow(mock_agent_runner_service).to receive(:generate_response).and_return(
          {
            'response' => '![image](https://example.com/item.png)',
            'response_parts' => [{ 'text' => '![image](https://example.com/item.png)', 'citation_indexes' => [] }]
          }
        )

        described_class.perform_now(conversation, assistant, responding_to_message.id)

        expect(conversation.messages.outgoing.where(private: false).last.content)
          .to eq(I18n.t('conversations.captain.empty_response_unusable'))
        expect(conversation.reload.status).to eq('pending')
      end

      it 'hands off when the model returned nothing at all' do
        allow(mock_agent_runner_service).to receive(:generate_response).and_return(
          {
            'response' => '',
            'response_parts' => []
          }
        )
        allow(Captain::Conversation::HandoffNoteService).to receive(:new)
          .and_return(instance_double(Captain::Conversation::HandoffNoteService, generate_note_content: 'Note', post_note!: nil))

        described_class.perform_now(conversation, assistant, responding_to_message.id)

        expect(conversation.reload.status).to eq('open')
        expect(conversation.label_list).to include('needs-human')
        expect(conversation.messages.outgoing.where(private: false).last.content)
          .to eq(I18n.t('conversations.captain.empty_response_handoff'))
      end
    end

    context 'when capturing assistant sessions' do
      let(:run_context) do
        {
          session_id: "#{account.id}_#{conversation.display_id}",
          current_agent: 'Assistant',
          turn_count: 1,
          conversation_history: [
            { role: :user, content: 'Hello' },
            { role: :assistant, content: 'Hey, welcome to Captain V2', agent_name: 'Assistant' }
          ],
          state: { cw_metadata: { faq_ids: [7, 9], document_ids: [3] } }
        }
      end
      let(:usage) do
        Agents::RunContext::Usage.new.tap do |u|
          u.input_tokens = 100
          u.output_tokens = 20
          u.total_tokens = 120
        end
      end
      let(:run_result) { Agents::RunResult.new(output: { 'response' => 'Hey, welcome to Captain V2' }, usage: usage, context: run_context) }

      before do
        allow(account).to receive(:feature_enabled?).and_return(false)
        allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(true)
        allow(mock_agent_runner_service).to receive(:last_run_result).and_return(run_result)
        conversation.contact.update!(name: 'Jane Doe')
      end

      it 'creates a session for a delivered response' do
        described_class.perform_now(conversation, assistant)

        session = Captain::AgentSession.last
        expect(session).to have_attributes(
          account_id: account.id,
          assistant_id: assistant.id,
          subject_id: conversation.id,
          subject_type: 'Conversation',
          result_id: conversation.messages.outgoing.last.id,
          result_type: 'Message',
          llm_model: 'openai-gpt-6-luna',
          credits_consumed: 1.0,
          faq_ids: [7, 9],
          cited_document_ids: [],
          document_ids: [3],
          scenario_ids: [],
          user_id: nil
        )
        expect(session).to be_session_assistant
        expect(session.run_context.first).to include('role' => 'user', 'content' => 'Hello')
      end

      it 'creates a zero-credit session when the handoff tool fired' do
        allow(mock_agent_runner_service).to receive(:handoff_completed?).and_return(true)
        allow(mock_agent_runner_service).to receive(:generate_response) do
          conversation.update!(status: :open)
          { 'response' => 'Let me connect you', 'handoff_tool_called' => true }
        end

        described_class.perform_now(conversation, assistant)

        session = Captain::AgentSession.last
        expect(session.credits_consumed).to eq(0.0)
        expect(session.result_id).to eq(conversation.messages.outgoing.where(private: false).last.id)
        expect(account.reload.usage_limits[:captain][:responses][:consumed]).to eq(0)
      end

      it 'attributes the handoff session to the private reason note when the tool recorded one' do
        allow(mock_agent_runner_service).to receive(:handoff_completed?).and_return(true)
        handoff_note = create(:message, conversation: conversation, account: account, message_type: :outgoing,
                                        private: true, sender: assistant, content: 'Needs a human')
        run_context[:state][:cw_metadata][:handoff_note_id] = handoff_note.id
        allow(mock_agent_runner_service).to receive(:generate_response) do
          conversation.update!(status: :open)
          { 'response' => 'Let me connect you', 'handoff_tool_called' => true }
        end

        described_class.perform_now(conversation, assistant)

        session = Captain::AgentSession.last
        expect(session.credits_consumed).to eq(0.0)
        expect(session.result_id).to eq(handoff_note.id)
      end

      it 'creates a zero-credit session when the handoff tool fired but failed to commit' do
        allow(mock_agent_runner_service).to receive(:generate_response).and_return({
                                                                                     'response' => 'I tried to hand off',
                                                                                     'handoff_tool_called' => true
                                                                                   })

        described_class.perform_now(conversation, assistant)

        session = Captain::AgentSession.last
        expect(session.credits_consumed).to eq(0.0)
        expect(session.result_id).to eq(conversation.messages.outgoing.where(private: false).last.id)
      end

      it 'still delivers the reply when session capture fails' do
        allow(Captain::AgentSession).to receive(:create!).and_raise(StandardError, 'capture failed')
        allow(ChatwootExceptionTracker).to receive(:new).and_call_original

        expect do
          described_class.perform_now(conversation, assistant)
        end.not_to raise_error

        expect(conversation.messages.outgoing.count).to eq(1)
        expect(conversation.messages.outgoing.last.content).to eq('Hey, welcome to Captain V2')
        expect(conversation.reload.status).to eq('pending')
        expect(ChatwootExceptionTracker).to have_received(:new)
      end
    end

    # Regression (PR #13417): wrapping create_handoff_message and bot_handoff! in the
    # same transaction defers the message's after_create_commit until commit, at which
    # point it clears waiting_since (bot_response). The handoff path must stay outside
    # the transaction so the callback fires before bot_handoff! sets waiting_since.
    context 'when handoff is requested' do
      let(:conversation) { create(:conversation, inbox: inbox, account: account, status: :pending) }
      let(:agent) { create(:user, account: account, role: :agent) }

      before do
        allow(account).to receive(:feature_enabled?).and_return(false)
        allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(false)
        allow(mock_llm_chat_service).to receive(:generate_response).and_return({ 'response' => 'conversation_handoff' })
      end

      it 'sets waiting_since to approximately the handoff time' do
        # Don't use freeze_time here: we need a real gap between the seeded waiting_since
        # and Time.current, otherwise "preserved" and "reset" both look identical.
        conversation.update!(waiting_since: 10.minutes.ago)

        described_class.perform_now(conversation, assistant)

        conversation.reload
        expect(conversation.status).to eq('open')
        expect(conversation.waiting_since).to be_within(5.seconds).of(Time.current)
      end

      it 'preserves waiting_since so a human reply consumes it for reply_time tracking' do
        described_class.perform_now(conversation, assistant)

        conversation.reload
        expect(conversation.waiting_since).to be_present

        # A human reply clears waiting_since (consumed by dispatch_create_events
        # to emit FIRST_REPLY_CREATED or REPLY_CREATED for reply_time tracking).
        create(:message, conversation: conversation, message_type: :outgoing,
                         sender: agent, account: account, inbox: inbox)
        expect(conversation.reload.waiting_since).to be_nil
      end
    end

    context 'when message contains an image' do
      let(:message_with_image) { create(:message, conversation: conversation, message_type: :incoming, content: 'Can you help with this error?') }
      let(:image_attachment) { message_with_image.attachments.create!(account: account, file_type: :image, external_url: 'https://example.com/error.jpg') }

      before do
        allow(account).to receive(:feature_enabled?).and_return(false)
        allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(false)
        image_attachment
      end

      it 'includes image URL directly in the message content for OpenAI vision analysis' do
        # Expect the generate_response to receive multimodal content with image URL
        expect(mock_llm_chat_service).to receive(:generate_response) do |**kwargs|
          history = kwargs[:message_history]
          last_entry = history.last
          expect(last_entry[:content]).to be_an(Array)
          expect(last_entry[:content].any? { |part| part[:type] == 'text' && part[:text] == 'Can you help with this error?' }).to be true
          expect(last_entry[:content].any? do |part|
            part[:type] == 'image_url' && part[:image_url][:url] == 'https://example.com/error.jpg'
          end).to be true
          { 'response' => 'I can see the error in your image. It appears to be a database connection issue.' }
        end

        described_class.perform_now(conversation, assistant)
      end
    end
  end

  describe 'retry mechanisms for image processing' do
    let(:conversation) { create(:conversation, inbox: inbox, account: account, status: :pending) }
    let(:mock_llm_chat_service) { instance_double(Captain::Llm::AssistantChatService) }
    let(:mock_message_builder) { instance_double(Captain::OpenAiMessageBuilderService) }

    before do
      allow(account).to receive(:feature_enabled?).and_return(false)
      allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(false)
      create(:message, conversation: conversation, content: 'Hello with image', message_type: :incoming)
      allow(Captain::Conversation::HandoffNoteService).to receive(:new)
        .and_return(instance_double(Captain::Conversation::HandoffNoteService, generate_note_content: 'Note', post_note!: nil))
      allow(Captain::Llm::AssistantChatService).to receive(:new).and_return(mock_llm_chat_service)
      allow(Captain::OpenAiMessageBuilderService).to receive(:new).with(message: anything).and_return(mock_message_builder)
      allow(mock_message_builder).to receive(:generate_content).and_return('Hello with image')
      allow(mock_llm_chat_service).to receive(:generate_response).and_return({ 'response' => 'Test response' })
    end

    context 'when ActiveStorage::FileNotFoundError occurs' do
      it 'handles file errors and triggers handoff' do
        allow(mock_message_builder).to receive(:generate_content)
          .and_raise(ActiveStorage::FileNotFoundError, 'Image file not found')

        # For retryable errors, the job should handle them and proceed with handoff
        described_class.perform_now(conversation, assistant)

        # Verify handoff occurred due to repeated failures
        expect(conversation.reload.status).to eq('open')
      end

      it 'succeeds when no error occurs' do
        # Don't raise any error, should succeed normally
        allow(mock_message_builder).to receive(:generate_content)
          .and_return('Image content processed successfully')

        described_class.perform_now(conversation, assistant)

        expect(conversation.messages.outgoing.count).to eq(1)
        expect(conversation.messages.outgoing.last.content).to eq('Test response')
      end
    end

    context 'when Faraday::BadRequestError occurs' do
      it 'handles API errors and triggers handoff' do
        allow(mock_llm_chat_service).to receive(:generate_response)
          .and_raise(Faraday::BadRequestError, 'Bad request to image service')
        allow(Rails.logger).to receive(:info).and_call_original

        described_class.perform_now(conversation, assistant)
        expect(conversation.reload.status).to eq('open')
        expect(Rails.logger).to have_received(:info).with(include('source=error reason=faraday_bad_request_error'))
      end

      it 'succeeds when no error occurs' do
        # Don't raise any error, should succeed normally
        allow(mock_llm_chat_service).to receive(:generate_response)
          .and_return({ 'response' => 'Response after retry' })

        described_class.perform_now(conversation, assistant)

        expect(conversation.messages.outgoing.last.content).to eq('Response after retry')
      end
    end

    context 'when image processing fails permanently' do
      before do
        allow(mock_message_builder).to receive(:generate_content)
          .and_raise(ActiveStorage::FileNotFoundError, 'Image permanently unavailable')
      end

      it 'triggers handoff after max retries' do
        # Since perform_now re-raises retryable errors, simulate the final failure after retries
        allow(mock_message_builder).to receive(:generate_content)
          .and_raise(StandardError, 'Max retries exceeded')

        expect(ChatwootExceptionTracker).to receive(:new).and_call_original

        described_class.perform_now(conversation, assistant)

        expect(conversation.reload.status).to eq('open')
      end
    end

    context 'when non-retryable error occurs' do
      let(:standard_error) { StandardError.new('Generic error') }

      before do
        allow(mock_llm_chat_service).to receive(:generate_response).and_raise(standard_error)
      end

      it 'handles error and triggers handoff' do
        expect(ChatwootExceptionTracker).to receive(:new)
          .with(standard_error, account: account)
          .and_call_original

        described_class.perform_now(conversation, assistant)

        expect(conversation.reload.status).to eq('open')
      end

      it 'ensures Current.executed_by is reset' do
        expect(Current).to receive(:executed_by=).with(assistant)
        expect(Current).to receive(:executed_by=).with(nil)

        described_class.perform_now(conversation, assistant)
      end
    end
  end

  describe 'job configuration' do
    it 'has retry_on configuration for retryable errors' do
      expect(described_class).to respond_to(:retry_on)
    end

    it 'defines MAX_MESSAGE_LENGTH constant' do
      expect(described_class::MAX_MESSAGE_LENGTH).to eq(10_000)
    end
  end

  describe 'out of office message after handoff' do
    let(:conversation) { create(:conversation, inbox: inbox, account: account, status: :pending) }
    let(:mock_llm_chat_service) { instance_double(Captain::Llm::AssistantChatService) }

    before do
      create(:message, conversation: conversation, content: 'Hello', message_type: :incoming)
      allow(Captain::Conversation::HandoffNoteService).to receive(:new).and_wrap_original do |original, **params|
        original.call(**params).tap { |service| allow(service).to receive(:generate_summary).and_return('Test summary') }
      end
      allow(Captain::Llm::AssistantChatService).to receive(:new).and_return(mock_llm_chat_service)
      allow(account).to receive(:feature_enabled?).and_return(false)
      allow(account).to receive(:feature_enabled?).with('captain_integration_v2').and_return(false)
    end

    context 'when handoff occurs outside business hours' do
      before do
        inbox.update!(
          working_hours_enabled: true,
          out_of_office_message: 'We are currently closed. Please leave your email.'
        )
        inbox.working_hours.find_by(day_of_week: Time.current.in_time_zone(inbox.timezone).wday).update!(
          closed_all_day: true,
          open_all_day: false
        )
        allow(mock_llm_chat_service).to receive(:generate_response).and_return({ 'response' => 'conversation_handoff' })
      end

      it 'sends out of office message after handoff' do
        expect do
          described_class.perform_now(conversation, assistant)
        end.to change { conversation.messages.template.count }.by(1)

        expect(conversation.reload.status).to eq('open')
        ooo_message = conversation.messages.template.last
        expect(ooo_message.content).to eq('We are currently closed. Please leave your email.')
      end
    end

    context 'when handoff occurs within business hours' do
      before do
        inbox.update!(
          working_hours_enabled: true,
          out_of_office_message: 'We are currently closed.'
        )
        inbox.working_hours.find_by(day_of_week: Time.current.in_time_zone(inbox.timezone).wday).update!(
          open_all_day: true,
          closed_all_day: false
        )
        allow(mock_llm_chat_service).to receive(:generate_response).and_return({ 'response' => 'conversation_handoff' })
      end

      it 'does not send out of office message after handoff' do
        expect do
          described_class.perform_now(conversation, assistant)
        end.not_to(change { conversation.messages.template.count })

        expect(conversation.reload.status).to eq('open')
      end
    end

    context 'when handoff occurs due to error outside business hours' do
      before do
        inbox.update!(
          working_hours_enabled: true,
          out_of_office_message: 'We are currently closed.'
        )
        inbox.working_hours.find_by(day_of_week: Time.current.in_time_zone(inbox.timezone).wday).update!(
          closed_all_day: true,
          open_all_day: false
        )
        allow(mock_llm_chat_service).to receive(:generate_response).and_raise(StandardError, 'API error')
      end

      it 'sends out of office message after error-triggered handoff' do
        expect do
          described_class.perform_now(conversation, assistant)
        end.to change { conversation.messages.template.count }.by(1)

        expect(conversation.reload.status).to eq('open')
        ooo_message = conversation.messages.template.last
        expect(ooo_message.content).to eq('We are currently closed.')
      end
    end

    context 'when no out of office message is configured' do
      before do
        inbox.update!(
          working_hours_enabled: true,
          out_of_office_message: nil
        )
        inbox.working_hours.find_by(day_of_week: Time.current.in_time_zone(inbox.timezone).wday).update!(
          closed_all_day: true,
          open_all_day: false
        )
        allow(mock_llm_chat_service).to receive(:generate_response).and_return({ 'response' => 'conversation_handoff' })
      end

      it 'does not send out of office message' do
        expect do
          described_class.perform_now(conversation, assistant)
        end.not_to(change { conversation.messages.template.count })
      end
    end
  end
end
