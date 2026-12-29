require 'rails_helper'

RSpec.describe Captain::Assistant::SessionCaptureService do
  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:conversation) { create(:conversation, account: account) }
  let(:result_message) { create(:message, account: account, conversation: conversation) }

  let(:usage) do
    Agents::RunContext::Usage.new.tap do |u|
      u.input_tokens = 120
      u.output_tokens = 40
      u.total_tokens = 160
    end
  end

  let(:conversation_history) do
    [
      { role: :user, content: 'Hi, my internet is not working' },
      { role: :assistant, content: 'Let me check', agent_name: 'Assistant' },
      { role: :user, content: 'CUST001' },
      { role: :assistant, content: '', agent_name: 'Assistant', tool_calls: [{ 'id' => 'call_1', 'name' => 'faq_lookup' }] },
      { role: :tool, content: 'Restart the modem', tool_call_id: 'call_1' },
      { role: :assistant, content: 'Please restart your modem', agent_name: 'Assistant' }
    ]
  end

  let(:run_context) do
    {
      session_id: "#{account.id}_#{conversation.display_id}",
      current_agent: 'Assistant',
      turn_count: 2,
      conversation_history: conversation_history,
      state: { cw_metadata: { faq_ids: [11, 12], document_ids: [5] } }
    }
  end

  let(:run_result) { Agents::RunResult.new(output: { 'response' => 'Please restart your modem' }, usage: usage, context: run_context) }

  let(:service) do
    described_class.new(
      assistant: assistant,
      conversation: conversation,
      run_result: run_result,
      result_message: result_message,
      credits_consumed: 1.0
    )
  end

  before do
    allow(assistant).to receive(:agent_model).and_return('gpt-5.2')
    allow(Resolv).to receive(:getaddresses).and_return(['93.184.216.34'])
  end

  describe '#capture' do
    it 'creates the session' do
      expect { service.capture }.to change(Captain::AgentSession, :count).by(1)
    end

    it 'does nothing when there is no run result' do
      service = described_class.new(
        assistant: assistant, conversation: conversation, run_result: nil,
        result_message: result_message, credits_consumed: 1.0
      )

      expect { service.capture }.not_to change(Captain::AgentSession, :count)
    end

    it 'does nothing when the run failed' do
      failed_result = Agents::RunResult.new(output: nil, error: StandardError.new('run failed'), context: run_context, usage: usage)
      service = described_class.new(
        assistant: assistant, conversation: conversation, run_result: failed_result,
        result_message: nil, credits_consumed: 0.0
      )

      expect { service.capture }.not_to change(Captain::AgentSession, :count)
    end

    it 'reports failures without raising' do
      allow(Captain::AgentSession).to receive(:create!).and_raise(StandardError, 'capture failed')
      allow(ChatwootExceptionTracker).to receive(:new).and_call_original

      expect { service.capture }.not_to raise_error
      expect(ChatwootExceptionTracker).to have_received(:new)
    end
  end

  describe '#capture!' do
    it 'creates an assistant session with all attributes' do
      session = service.capture!

      expect(session).to have_attributes(
        account_id: account.id,
        assistant_id: assistant.id,
        subject_id: conversation.id,
        subject_type: 'Conversation',
        result_id: result_message.id,
        result_type: 'Message',
        llm_model: 'openai-gpt-5.2',
        credits_consumed: 1.0,
        faq_ids: [11, 12],
        used_faq_ids: [],
        cited_document_ids: [],
        document_ids: [5],
        scenario_ids: [],
        user_id: nil
      )
      expect(session).to be_session_assistant
    end

    it 'stores the trimmed current turn in run_context' do
      history = service.capture!.run_context
      expect(history.size).to eq(4)
      expect(history.first).to include('role' => 'user', 'content' => 'CUST001')
    end

    it 'stores multimodal content without cached attachment bytes' do
      content = RubyLLM::Content.new('See image', ['https://example.com/image.jpg'])
      content.attachments.first.instance_variable_set(:@content, "\xFF\xD8\xFF\xE0JFIF".b)
      run_context[:conversation_history] = [
        { role: :user, content: content },
        { role: :assistant, content: 'I can see the image', agent_name: 'Assistant' }
      ]

      history = service.capture!.run_context

      expect(history.first).to include(
        'role' => 'user',
        'content' => {
          'text' => 'See image',
          'attachments' => [{ 'type' => 'image', 'source' => 'https://example.com/image.jpg' }]
        }
      )
    end

    it 'stores the full history when it contains no user message' do
      run_context[:conversation_history] = conversation_history.reject { |message| message[:role] == :user }

      history = service.capture!.run_context

      expect(history.size).to eq(4)
    end

    it 'handles a successful run result without context or usage' do
      run_result = Agents::RunResult.new(output: { 'response' => 'Hello' })
      service = described_class.new(
        assistant: assistant, conversation: conversation, run_result: run_result,
        result_message: result_message, credits_consumed: 1.0
      )

      session = service.capture!

      expect(session.result).to eq(result_message)
      expect(session.faq_ids).to eq([])
      expect(session.used_faq_ids).to eq([])
      expect(session.cited_document_ids).to eq([])
      expect(session.document_ids).to eq([])
      expect(session.run_context).to eq([])
    end

    it 'stores only selected customer-visible document citations' do
      cited_document = create(:captain_document, assistant: assistant, account: account, status: :available, external_link: 'https://help.example.com/reset-password')
      cited_faq = create(:captain_assistant_response, assistant: assistant, documentable: cited_document)
      retrieved_document = create(:captain_document, assistant: assistant, account: account, status: :available, external_link: 'https://help.example.com/change-email')
      retrieved_faq = create(:captain_assistant_response, assistant: assistant, documentable: retrieved_document)
      user = create(:user, account: account)
      used_faq = create(:captain_assistant_response, assistant: assistant, documentable: user, status: :approved)
      assistant.update!(config: assistant.config.merge('feature_citation' => true))
      run_context[:state] = {
        :cw_metadata => {
          faq_ids: [cited_faq.id, retrieved_faq.id, used_faq.id],
          used_faq_ids: [used_faq.id],
          document_ids: [cited_document.id, retrieved_document.id]
        },
        Captain::Assistant::CITATION_SOURCES_STATE_KEY => { 1 => "faq:#{cited_faq.id}", 2 => "doc:#{retrieved_document.id}" }
      }
      run_result.output = {
        'response_parts' => [{ 'text' => 'Reset your password from settings.', 'citation_indexes' => [1] }]
      }
      result_message.update!(
        additional_attributes: {
          Captain::Assistant::ResponseParts::MESSAGE_ATTRIBUTE_KEY => run_result.output['response_parts']
        }
      )

      session = service.capture!

      expect(session.faq_ids).to contain_exactly(cited_faq.id, retrieved_faq.id, used_faq.id)
      expect(session.used_faq_ids).to eq([used_faq.id])
      expect(session.cited_document_ids).to eq([cited_document.id])
    end

    it 'does not store citations when citations are disabled' do
      document = create(:captain_document, assistant: assistant, account: account, status: :available, external_link: 'https://help.example.com/reset-password')
      run_context[:state][Captain::Assistant::CITATION_SOURCES_STATE_KEY] = { 1 => document.id }
      run_result.output = {
        'response_parts' => [{ 'text' => 'Reset your password from settings.', 'citation_indexes' => [1] }]
      }

      expect(service.capture!.cited_document_ids).to eq([])
    end

    it 'stores every source of the turn and marks the cited ones and shown product cards as used' do
      run_context[:state].merge!(
        Captain::Assistant::CITATION_SOURCES_STATE_KEY => { 1 => 'faq:11', 2 => 'faq:12', 3 => 'product:agras-t40' },
        Captain::Assistant::CITATION_DETAILS_STATE_KEY => {
          'faq:11' => { kind: 'faq', title: 'How do I reset my modem?', excerpt: 'Hold reset for 10 seconds.', faq_id: 11 },
          'faq:12' => { kind: 'faq', title: 'Opening hours', faq_id: 12 },
          'product:agras-t40' => { kind: 'product', title: 'DJI Agras T40', url: 'https://shop.example.com/products/agras-t40' }
        }
      )
      run_result.output = {
        'response_parts' => [{ 'text' => 'Hold reset for 10 seconds.', 'citation_indexes' => [1] }],
        'product_handles' => ['AGRAS-T40']
      }

      expect(service.capture!.sources).to eq(
        [
          { 'index' => 1, 'reference' => 'faq:11', 'used' => true, 'kind' => 'faq', 'title' => 'How do I reset my modem?',
            'excerpt' => 'Hold reset for 10 seconds.', 'faq_id' => 11 },
          { 'index' => 2, 'reference' => 'faq:12', 'used' => false, 'kind' => 'faq', 'title' => 'Opening hours', 'faq_id' => 12 },
          { 'index' => 3, 'reference' => 'product:agras-t40', 'used' => true, 'kind' => 'product', 'title' => 'DJI Agras T40',
            'url' => 'https://shop.example.com/products/agras-t40' }
        ]
      )
    end

    it 'shows the sources found on the answer but not on the handoff note' do
      note = create(:message, account: account, conversation: conversation, private: true)
      run_context[:state][:cw_metadata][:handoff_note_id] = note.id
      run_context[:state][Captain::Assistant::CITATION_SOURCES_STATE_KEY] = { 1 => 'faq:11', 2 => 'faq:12' }

      service.capture!

      expect(result_message.reload.additional_attributes['captain_sources_found']).to eq(2)
      expect(note.reload.additional_attributes).not_to have_key('captain_sources_found')
    end

    it 'marks a source as used when an uncited reply repeats its wording' do
      run_context[:state].merge!(
        Captain::Assistant::CITATION_SOURCES_STATE_KEY => { 1 => 'doc:7', 2 => 'doc:8' },
        Captain::Assistant::CITATION_DETAILS_STATE_KEY => {
          'doc:7' => { kind: 'document', title: 'Retention playbook',
                       excerpt: 'Learn how a 5% improvement in retention can boost profits by up to 95%.' },
          'doc:8' => { kind: 'document', title: 'Pricing', excerpt: 'Plans start at ten euros per month.' }
        }
      )
      run_result.output = {
        'response_parts' => [{ 'text' => 'A 5% improvement in retention can boost profits by up to 95%.', 'citation_indexes' => [] }]
      }

      expect(service.capture!.sources.map { |source| source.values_at('reference', 'used', 'used_by') })
        .to eq([['doc:7', true, 'overlap'], ['doc:8', false, nil]])
    end

    it 'extracts every scenario that authored a message in the current turn' do
      first_scenario = create(:captain_scenario, assistant: assistant, account: account)
      second_scenario = create(:captain_scenario, assistant: assistant, account: account)
      run_context[:conversation_history] = [
        { role: :user, content: 'Help with my refund' },
        { role: :assistant, content: '', agent_name: first_scenario.handoff_key, tool_calls: [] },
        { role: :assistant, content: 'Checking', agent_name: second_scenario.handoff_key },
        { role: :assistant, content: 'Done', agent_name: first_scenario.handoff_key }
      ]
      run_context[:current_agent] = 'Assistant'

      expect(service.capture!.scenario_ids).to eq([first_scenario.id, second_scenario.id])
    end

    it 'leaves scenario ids empty for the primary assistant agent' do
      run_context[:current_agent] = 'Assistant'

      expect(service.capture!.scenario_ids).to eq([])
    end

    it 'does not capture a scenario belonging to another assistant' do
      scenario = create(:captain_scenario, assistant: create(:captain_assistant, account: account), account: account)
      run_context[:conversation_history] = [
        { role: :user, content: 'Help' },
        { role: :assistant, content: 'No', agent_name: scenario.handoff_key }
      ]

      expect(service.capture!.scenario_ids).to eq([])
    end
  end

  describe 'knowledge gaps' do
    let!(:customer_message) do
      create(:message, account: account, conversation: conversation, message_type: :incoming, content: 'Do you ship to Spain?')
    end

    before { run_context[:state][:responding_to_message_id] = customer_message.id }

    it 'records a gap when the AI searched and the reply used no source' do
      service.capture!

      gap = assistant.knowledge_gaps.sole
      expect(gap).to have_attributes(question: 'Do you ship to Spain?', occurrences_count: 1)
      expect(gap.occurrences.sole).to have_attributes(conversation_id: conversation.id, message_id: customer_message.id, reason: 'no_source')
    end

    it 'records no gap when the reply used a found source' do
      run_context[:state][:cw_metadata][:used_faq_ids] = [11]

      service.capture!

      expect(assistant.knowledge_gaps).to be_empty
    end

    it 'records no gap when the AI did not search' do
      run_context[:conversation_history] = [{ role: :user, content: 'Hi' }, { role: :assistant, content: 'Hello!', agent_name: 'Assistant' }]

      service.capture!

      expect(assistant.knowledge_gaps).to be_empty
    end

    it 'records a gap for a direct knowledge route without sources' do
      run_context[:conversation_history] = [{ role: :user, content: 'Do you ship to Spain?' }]
      run_context[:state][:intent_route] = 'faq_kb'

      service.capture!

      expect(assistant.knowledge_gaps.sole.occurrences.sole.reason).to eq('no_source')
    end

    it 'records a gap for a missing-knowledge handoff' do
      run_context[:conversation_history] = [{ role: :user, content: 'Do you ship to Spain?' }]
      run_context[:state][:captain_handoff_reason_category] = 'missing_knowledge'

      service.capture!

      expect(assistant.knowledge_gaps.sole.occurrences.sole.reason).to eq('handoff')
    end

    it 'records no gap when the customer asked for a human' do
      run_context[:conversation_history] = [{ role: :user, content: 'Can I talk to a person?' }]
      run_context[:state][:captain_handoff_reason_category] = 'customer_request'

      service.capture!

      expect(assistant.knowledge_gaps).to be_empty
    end
  end
end
