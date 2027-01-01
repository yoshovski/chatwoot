# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Captain::Assistant::AgentRunnerService do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:contact) { create(:contact, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:scenario) { create(:captain_scenario, assistant: assistant, account: account, enabled: true) }

  let(:mock_runner) { instance_double(Agents::AgentRunner) }
  let(:mock_agent) { instance_double(Agents::Agent, tools: []) }
  let(:mock_scenario_agent) { instance_double(Agents::Agent, tools: []) }
  let(:mock_result) do
    instance_double(
      Agents::RunResult,
      output: {
        'response_parts' => [{ 'text' => 'Test response', 'citation_indexes' => [] }],
        'reasoning' => 'Test reasoning'
      },
      context: nil,
      error: nil
    )
  end

  let(:message_history) do
    [
      { role: 'user', content: 'Hello there' },
      { role: 'assistant', content: 'Hi! How can I help you?', agent_name: 'Assistant' },
      { role: 'user', content: 'I need help with my account' }
    ]
  end

  def run_options(**attributes)
    described_class::RunOptions.new(**attributes)
  end

  before do
    allow(assistant).to receive(:agent).and_return(mock_agent)
    scenarios_relation = instance_double(Captain::Scenario)
    allow(scenarios_relation).to receive(:enabled).and_return([scenario])
    allow(assistant).to receive(:scenarios).and_return(scenarios_relation)
    allow(scenario).to receive(:agent).and_return(mock_scenario_agent)
    allow(Agents::Runner).to receive(:with_agents).and_return(mock_runner)
    allow(mock_runner).to receive(:run).and_return(mock_result)
    allow(mock_runner).to receive(:on_tool_complete).and_return(mock_runner)
    allow(mock_runner).to receive(:on_run_complete).and_return(mock_runner)
    allow(mock_runner).to receive(:on_chat_created).and_return(mock_runner)
    allow(mock_agent).to receive(:register_handoffs)
    allow(mock_scenario_agent).to receive(:register_handoffs)
  end

  describe 'duplicate structured completions' do
    let(:service) { described_class.new(assistant: assistant) }
    let(:valid) { { response_parts: [{ text: '¿Cuántos?', citation_indexes: [] }], handoff_requested: false }.to_json }

    before { allow(service).to receive(:response_schema_for_runner).and_return(Captain::ResponseSchema) }

    it 'keeps one identical, valid response without another model call' do
      result = Struct.new(:error, :output).new(nil, "#{valid}\n#{valid}")
      service.send(:validate_agent_result!, result)
      expect(result.output).to eq(JSON.parse(valid))
    end

    it 'rejects conflicting, incomplete or malformed completions' do
      [valid + valid.sub('false', 'true'), '{}{}', '{bad}{bad}', valid * 3].each do |raw|
        result = Struct.new(:error, :output).new(nil, raw)
        expect { service.send(:validate_agent_result!, result) }.to raise_error(TypeError)
      end
    end
  end

  describe '#initialize' do
    it 'sets instance variables correctly' do
      service = described_class.new(assistant: assistant, conversation: conversation)

      expect(service.instance_variable_get(:@assistant)).to eq(assistant)
      expect(service.instance_variable_get(:@conversation)).to eq(conversation)
      expect(service.instance_variable_get(:@callbacks)).to eq({})
    end

    it 'accepts callbacks parameter' do
      callbacks = { on_agent_thinking: proc { |x| x } }
      service = described_class.new(assistant: assistant, run_options: run_options(callbacks: callbacks))

      expect(service.instance_variable_get(:@callbacks)).to eq(callbacks)
    end

    it 'accepts the message id it is responding to' do
      service = described_class.new(
        assistant: assistant,
        conversation: conversation,
        run_options: run_options(responding_to_message_id: 123)
      )

      expect(service.instance_variable_get(:@responding_to_message_id)).to eq(123)
    end

    it 'accepts reply suggestion mode' do
      service = described_class.new(
        assistant: assistant,
        run_options: run_options(source: described_class::REPLY_SUGGESTION_SOURCE)
      )

      expect(service.instance_variable_get(:@source)).to eq('copilot_reply_suggestion')
      expect(service.send(:trace_config)).to include(
        name: 'llm.captain.copilot.agent',
        tags: ['copilot']
      )
    end
  end

  describe '#build_and_wire_agents' do
    it 'builds the graph from the selected runtime scenarios' do
      runtime_configuration = instance_double(
        Captain::Playground::Configuration,
        scenarios: [scenario],
        agent_name_for: 'scenario_runtime_agent'
      )
      service = described_class.new(
        assistant: assistant,
        run_options: run_options(runtime_configuration: runtime_configuration)
      )

      expect(assistant).to receive(:agent)
        .with(runtime_configuration: runtime_configuration, response_schema: Captain::ResponseSchema).and_return(mock_agent)
      expect(scenario).to receive(:agent).with(
        runtime_configuration: runtime_configuration,
        runtime_agent_name: 'scenario_runtime_agent',
        response_schema: Captain::ResponseSchema
      ).and_return(mock_scenario_agent)

      expect(service.send(:build_and_wire_agents)).to eq([mock_agent, mock_scenario_agent])
    end

    it 'keeps only reply-safe tools and excludes scenarios in reply suggestion mode' do
      faq_tool = Captain::Tools::FaqLookupTool.new(assistant)
      handoff_tool = Captain::Tools::HandoffTool.new(assistant)
      get_tool = Captain::Tools::HttpTool.new(assistant, create(:captain_custom_tool, account: account, http_method: 'GET'))
      post_tool = Captain::Tools::HttpTool.new(assistant, create(:captain_custom_tool, account: account, http_method: 'POST'))
      private_note_tool = Captain::Tools::AddPrivateNoteTool.new(assistant)
      assistant_agent = Agents::Agent.new(name: 'assistant', tools: [faq_tool, handoff_tool, get_tool, post_tool, private_note_tool])
      service = described_class.new(
        assistant: assistant,
        conversation: conversation,
        run_options: run_options(source: described_class::REPLY_SUGGESTION_SOURCE)
      )

      allow(assistant).to receive(:agent).and_return(assistant_agent)
      expect(assistant).not_to receive(:scenarios)

      configured_assistant = service.send(:build_and_wire_agents).sole

      expect(configured_assistant.tools).to contain_exactly(faq_tool, get_tool)
      expect(configured_assistant.handoff_agents).to be_empty
    end

    it 'drops the handoff tool when the assistant keeps conversations while the team is offline' do
      faq_tool = Captain::Tools::FaqLookupTool.new(assistant)
      handoff_tool = Captain::Tools::HandoffTool.new(assistant)
      assistant.update!(config: assistant.config.merge('handoff_when_offline' => 'keep'))
      service = described_class.new(assistant: assistant, conversation: conversation)

      allow(assistant).to receive(:agent).and_return(Agents::Agent.new(name: 'assistant', tools: [faq_tool, handoff_tool]))

      expect(service.send(:build_assistant_agent).tools).to contain_exactly(faq_tool)
    end

    it 'uses the Copilot prompt without changing the Assistant prompt path' do
      assistant_agent = Agents::Agent.new(name: 'assistant')
      service = described_class.new(
        assistant: assistant,
        conversation: conversation,
        run_options: run_options(source: described_class::REPLY_SUGGESTION_SOURCE)
      )
      context = instance_double(Agents::RunContext)

      allow(assistant).to receive(:agent).and_return(assistant_agent)
      expect(assistant).not_to receive(:scenarios)
      expect(assistant).to receive(:agent_instructions)
        .with(context, prompt_template: 'copilot_reply_suggestion')
        .and_return('Copilot instructions')

      configured_assistant = service.send(:build_and_wire_agents).first

      expect(configured_assistant.instructions.call(context)).to eq('Copilot instructions')
    end
  end

  describe '#generate_response' do
    subject(:service) { described_class.new(assistant: assistant, conversation: conversation) }

    it 'repairs wrong-language prose without running the agent and its tools again' do
      assistant.update!(config: assistant.config.merge('default_reply_locale' => 'it', 'allowed_reply_locales' => ['it']))
      expect(mock_runner).to receive(:run).once do |_input, context:, max_turns:|
        expect(context.dig(:state, :customer_reply_locale)).to eq('it')
        expect(max_turns).to eq(10)
        Agents::RunResult.new(
          output: { 'response' => 'Your package is ready. You can collect it at the front desk.' },
          context: context, messages: [], usage: Agents::RunContext::Usage.new
        )
      end
      rewriter = instance_double(Captain::Assistant::ResponseRewriter)
      allow(Captain::Assistant::ResponseRewriter).to receive(:new).and_return(rewriter)
      expect(rewriter).to receive(:rewrite).with(an_instance_of(Agents::RunResult), response_parts: anything, locale: 'it') do |result|
        result.output = { 'response_parts' => [{ 'text' => 'Il pacco è pronto. Puoi ritirarlo alla reception.', 'citation_indexes' => [] }] }
        result
      end

      expect(service.generate_response(message_history: message_history)['response']).to eq('Il pacco è pronto. Puoi ritirarlo alla reception.')
    end

    describe 'the language of what stands next to the answer' do
      let(:answer) { 'Sì, è disponibile anche con un piano di protezione che copre i danni accidentali.' }

      def locale_after(answer, question: 'quanto costa?')
        allow(mock_runner).to receive(:run) do |_input, context:, **|
          Agents::RunResult.new(output: { 'response' => answer }, context: context, messages: [], usage: Agents::RunContext::Usage.new)
        end
        runner = described_class.new(assistant: assistant, conversation: conversation)
        runner.generate_response(message_history: [{ role: 'user', content: question }])
        runner.last_run_result.context.dig(:state, :customer_reply_locale)
      end

      before { conversation.update!(additional_attributes: { 'browser_language' => 'es' }) }

      it 'is the language the assistant chose, and nothing told it which one to take' do
        expect(mock_runner).to receive(:run) do |_input, context:, **|
          expect(context[:state]).not_to have_key(:customer_reply_locale)
          Agents::RunResult.new(output: { 'response' => answer }, context: context, messages: [], usage: Agents::RunContext::Usage.new)
        end
        service.generate_response(message_history: message_history)
        expect(service.last_run_result.context.dig(:state, :customer_reply_locale)).to eq('it')

        expect(locale_after('Yes, it is also available with a protection plan that covers damage.')).to eq('en')
      end

      it 'follows the visitor, then the chat so far, then the browser when the answer is too short to tell' do
        expect(locale_after('Sì, certo.')).to eq('es')
        expect(locale_after('Ja, klar.', question: 'Gibt es auch eine Versicherung für die Drohne?')).to eq('de')

        Captain::Conversation::CustomerLocale.record(conversation.reload, 1, 'it')
        expect(locale_after('Sì, certo.')).to eq('it')
      end

      it 'does not trust a guess about a handful of words, also with a long link behind them' do
        link = 'https://www.example.com/collections/drones-for-inspection/products/mavic-3-thermal-combo'
        ["Gerne: [Rückgabe](#{link})", 'Mavic 3 Thermal, 7309 USD'].each { |short| expect(locale_after(short)).to eq('es'), short }
      end

      it 'keeps the language of the chat after a photo without a text, whose words are ours' do
        Captain::Conversation::CustomerLocale.record(conversation.reload, 1, 'it')
        prompt = Captain::OpenAiMessageBuilderService::ATTACHMENT_PROMPT

        expect(locale_after('Che bella foto!', question: prompt)).to eq('it')
        photo = [{ type: 'text', text: prompt }, { type: 'image_url', image_url: { url: 'https://example.com/photo.jpg' } }]
        expect(locale_after('Che bella foto!', question: photo)).to eq('it')
      end

      it 'stays the one the settings allow' do
        assistant.update!(config: assistant.config.merge('default_reply_locale' => 'en', 'allowed_reply_locales' => ['en']))
        rewriter = instance_double(Captain::Assistant::ResponseRewriter)
        allow(Captain::Assistant::ResponseRewriter).to receive(:new).and_return(rewriter)
        allow(rewriter).to receive(:rewrite) do |result, **|
          result.output = { 'response_parts' => [{ 'text' => 'Yes, it also comes with a protection plan.', 'citation_indexes' => [] }] }
          result
        end

        expect(locale_after(answer)).to eq('en')
      end
    end

    it 'drops a follow-up in the wrong language, but not the decision to stay silent' do
      assistant.update!(config: assistant.config.merge('default_reply_locale' => 'it', 'allowed_reply_locales' => ['it']))
      follow_up = { 'stay_silent' => true, 'text' => 'Would you like to see which batteries fit your drone?', 'wait' => 'usual' }
      allow(mock_runner).to receive(:run) do |_input, context:, **|
        Agents::RunResult.new(output: { 'response' => 'Grazie a te, ti auguro una buona giornata e a presto!', 'if_quiet' => follow_up },
                              context: context, messages: [], usage: Agents::RunContext::Usage.new)
      end

      expect(service.generate_response(message_history: message_history)['if_quiet']).to eq('stay_silent' => true, 'wait' => 'usual')
    end

    it 'builds agents and wires them together' do
      expect(assistant).to receive(:agent).and_return(mock_agent)
      scenarios_relation = instance_double(Captain::Scenario)
      allow(scenarios_relation).to receive(:enabled).and_return([scenario])
      expect(assistant).to receive(:scenarios).and_return(scenarios_relation)
      expect(scenario).to receive(:agent).and_return(mock_scenario_agent)
      expect(mock_agent).to receive(:register_handoffs).with(mock_scenario_agent)
      expect(mock_scenario_agent).to receive(:register_handoffs).with(mock_agent)

      service.generate_response(message_history: message_history)
    end

    it 'creates runner with agents' do
      expect(Agents::Runner).to receive(:with_agents).with(mock_agent, mock_scenario_agent)

      service.generate_response(message_history: message_history)
    end

    it 'blocks re-entry after a scenario returns control and allows scenario entry on the next user turn' do
      callback = nil
      allow(mock_runner).to receive(:on_chat_created) { |&block| callback = block }
      service.generate_response(message_history: message_history)

      active_scenario = 'scenario_13_business_lead_follow-up_agent'
      scenario_tool = :handoff_to_scenario_13_business_lead_followup_agent
      assistant_tool = :handoff_to_rental_assistant
      options = { scenario_tool => :lead_intake, :handoff_to_scenario_14_support_agent => :support, :handoff => :human }
      scenario_chat = instance_double(RubyLLM::Chat, tools: { assistant_tool => :return })
      assistant_chat = instance_double(RubyLLM::Chat, tools: options.dup)
      run_context = Agents::RunContext.new({})

      callback.call(scenario_chat, active_scenario, 'model', run_context)
      expect(scenario_chat.tools).to have_key(assistant_tool)

      callback.call(assistant_chat, 'rental_assistant', 'model', run_context)
      expect(assistant_chat.tools).to eq(handoff: :human)

      next_chat = instance_double(RubyLLM::Chat, tools: options.dup)
      callback.call(next_chat, 'rental_assistant', 'model', Agents::RunContext.new({}))
      expect(next_chat.tools).to eq(options)
    end

    it 'limits the time of every model turn' do
      callback = nil
      allow(mock_runner).to receive(:on_chat_created) { |&block| callback = block }
      service.generate_response(message_history: message_history)

      chat = instance_double(RubyLLM::Chat, tools: {}, with_context: nil)
      callback.call(chat, 'rental_assistant', 'model', Agents::RunContext.new({}))

      expect(chat).to have_received(:with_context) do |context|
        expect(context.config).to have_attributes(request_timeout: 25, max_retries: 1)
      end
    end

    it 'keeps a message with the scenario it was just passed to' do
      callback = nil
      allow(mock_runner).to receive(:on_chat_created) { |&block| callback = block }
      service.generate_response(message_history: message_history)

      run_context = Agents::RunContext.new({})
      callback.call(instance_double(RubyLLM::Chat, tools: {}), 'rental_assistant', 'model', run_context)
      scenario_chat = instance_double(RubyLLM::Chat, tools: { handoff_to_rental_assistant: :return, handoff: :human })
      callback.call(scenario_chat, 'scenario_13_business_lead_follow-up_agent', 'model', run_context)

      expect(scenario_chat.tools).to eq(handoff: :human)
    end

    it 'runs agent with extracted user message and context' do
      expected_context = hash_including(
        session_id: "#{account.id}_#{conversation.display_id}",
        conversation_history: [
          { role: :user, content: 'Hello there', agent_name: nil },
          { role: :assistant, content: 'Hi! How can I help you?', agent_name: 'Assistant' }
        ],
        state: hash_including(
          account_id: account.id,
          assistant_id: assistant.id,
          conversation: hash_including(id: conversation.id),
          contact: hash_including(id: contact.id)
        )
      )

      expect(mock_runner).to receive(:run).with(
        'I need help with my account',
        context: expected_context,
        max_turns: 10
      )

      service.generate_response(message_history: message_history)
    end

    it 'adds the responding message id to the runner state' do
      service = described_class.new(
        assistant: assistant,
        conversation: conversation,
        run_options: run_options(responding_to_message_id: 123)
      )

      expect(mock_runner).to receive(:run).with(
        'I need help with my account',
        context: hash_including(state: hash_including(responding_to_message_id: 123)),
        max_turns: 10
      )

      service.generate_response(message_history: message_history)
    end

    context 'when the latest user message is multimodal' do
      let(:multimodal_message_history) do
        [
          { role: 'assistant', content: 'Please share a screenshot' },
          {
            role: 'user',
            content: [
              { type: 'text', text: 'What does this error mean?' },
              { type: 'image_url', image_url: { url: 'https://example.com/error.png' } }
            ]
          }
        ]
      end

      it 'passes image attachments to the runner input' do
        expect(mock_runner).to receive(:run) do |input, context:, max_turns:|
          expect(input).to be_a(RubyLLM::Content)
          expect(input.text).to eq('What does this error mean?')
          expect(input.attachments.first.source.to_s).to eq('https://example.com/error.png')
          expect(context[:conversation_history]).to eq([{ role: :assistant, content: 'Please share a screenshot', agent_name: nil }])
          expect(max_turns).to eq(10)
        end

        service.generate_response(message_history: multimodal_message_history)
      end

      it 'preserves multimodal content in earlier history messages' do
        history_with_prior_image = [
          {
            role: 'user',
            content: [
              { type: 'text', text: 'Here is my error screenshot' },
              { type: 'image_url', image_url: { url: 'https://example.com/error.png' } }
            ]
          },
          { role: 'assistant', content: 'I see the error. Try restarting.' },
          { role: 'user', content: 'It still does not work' }
        ]

        expect(mock_runner).to receive(:run) do |input, context:, max_turns:|
          expect(input).to eq('It still does not work')
          # The earlier user message with the image should preserve the multimodal array
          first_history_msg = context[:conversation_history].first
          expect(first_history_msg[:content]).to be_a(Array)
          expect(first_history_msg[:content]).to include(
            { type: 'text', text: 'Here is my error screenshot' },
            { type: 'image_url', image_url: { url: 'https://example.com/error.png' } }
          )
          expect(max_turns).to eq(10)
        end

        service.generate_response(message_history: history_with_prior_image)
      end

      it 'stores multimodal trace payloads in runner context' do
        expect(mock_runner).to receive(:run) do |_input, context:, max_turns:|
          expect(context[:captain_v2_trace_input]).to include('image_url')
          expect(context[:captain_v2_trace_current_input]).to include('image_url')
          expect(max_turns).to eq(10)
        end

        service.generate_response(message_history: multimodal_message_history)
      end
    end

    it 'processes and formats agent result' do
      result = service.generate_response(message_history: message_history)

      expect(result).to eq({
                             'response_parts' => [{ 'text' => 'Test response', 'citation_indexes' => [] }],
                             'response' => 'Test response',
                             'reasoning' => 'Test reasoning',
                             'agent_name' => nil,
                             'handoff_tool_called' => false
                           })
    end

    it 'exposes the raw run result via last_run_result' do
      service.generate_response(message_history: message_history)

      expect(service.last_run_result).to eq(mock_result)
    end

    context 'when the runner returns an error result' do
      let(:error) { StandardError.new('Agent run failed') }
      let(:mock_result) { instance_double(Agents::RunResult, output: nil, context: nil, error: error) }

      before do
        allow(ChatwootExceptionTracker).to receive(:new).and_return(
          instance_double(ChatwootExceptionTracker, capture_exception: true)
        )
      end

      it 'returns an error response instead of formatting an empty output' do
        result = service.generate_response(message_history: message_history)

        expect(result).to include(
          'response' => 'conversation_handoff',
          'error' => true,
          'error_reason' => 'standard_error'
        )
        expect(result['reasoning']).to eq('The assistant could not complete this request.')
      end
    end

    context 'when handoff tool was called during agent execution' do
      let(:runner_context) { { captain_v2_handoff_tool_called: true } }
      let(:mock_result) do
        instance_double(
          Agents::RunResult,
          output: {
            'response_parts' => [{ 'text' => 'Let me connect you', 'citation_indexes' => [] }],
            'reasoning' => 'A human is needed'
          },
          context: runner_context,
          error: nil
        )
      end

      it 'includes handoff_tool_called flag in response' do
        result = service.generate_response(message_history: message_history)

        expect(result).to eq({
                               'response' => 'Let me connect you',
                               'response_parts' => [{ 'text' => 'Let me connect you', 'citation_indexes' => [] }],
                               'reasoning' => 'A human is needed',
                               'agent_name' => nil,
                               'handoff_tool_called' => true
                             })
      end
    end

    context 'when no scenarios are enabled' do
      before do
        scenarios_relation = instance_double(Captain::Scenario)
        allow(scenarios_relation).to receive(:enabled).and_return([])
        allow(assistant).to receive(:scenarios).and_return(scenarios_relation)
      end

      it 'only uses assistant agent' do
        expect(Agents::Runner).to receive(:with_agents).with(mock_agent)
        expect(mock_agent).not_to receive(:register_handoffs)

        service.generate_response(message_history: message_history)
      end
    end

    context 'when agent result is a string' do
      let(:mock_result) do
        output = { reasoning: 'Internal analysis', response_parts: [{ text: 'Which model?', citation_indexes: [] }] }.to_json
        instance_double(Agents::RunResult, output: "#{output}\n#{output}", context: nil, error: nil)
      end

      it 'rejects malformed structured output without exposing it as customer text' do
        result = service.generate_response(message_history: message_history)

        expect(result).to eq({
                               'response' => 'conversation_handoff',
                               'response_parts' => [{ 'text' => 'conversation_handoff', 'citation_indexes' => [] }],
                               'reasoning' => 'The assistant could not complete this request.',
                               'error' => true,
                               'error_reason' => 'type_error',
                               'handoff_tool_called' => false
                             })
      end
    end

    context 'when structured response parts contain invalid values' do
      let(:assistant) { create(:captain_assistant, account: account, config: { 'feature_citation' => true }) }
      let(:mock_result) do
        instance_double(
          Agents::RunResult,
          output: {
            'response_parts' => [
              { 'text' => '  First part  ', 'citation_indexes' => [2, 2, 0, '1', 'https://model.example/source'] },
              { 'text' => '   ', 'citation_indexes' => [1] },
              'invalid',
              { 'text' => 'Second part', 'citation_indexes' => [1] }
            ],
            'reasoning' => 'Test reasoning'
          },
          context: nil,
          error: nil
        )
      end

      it 'keeps valid ordered parts and derives the compatibility response string' do
        result = service.generate_response(message_history: message_history)

        expect(result['response_parts']).to eq(
          [
            { 'text' => 'First part', 'citation_indexes' => [2] },
            { 'text' => 'Second part', 'citation_indexes' => [1] }
          ]
        )
        expect(result['response']).to eq("First part\n\nSecond part")
      end
    end

    context 'when citations are disabled' do
      let(:mock_result) do
        instance_double(
          Agents::RunResult,
          output: {
            'response_parts' => [{ 'text' => 'FAQ-backed response', 'citation_indexes' => [1] }],
            'reasoning' => 'Test reasoning'
          },
          context: nil,
          error: nil
        )
      end

      it 'keeps model-provided citation indexes, so the reply can still link its sources' do
        result = service.generate_response(message_history: message_history)

        expect(result['response_parts']).to eq(
          [{ 'text' => 'FAQ-backed response', 'citation_indexes' => [1] }]
        )
      end
    end

    context 'when a structured response exceeds the channel limit' do
      let(:channel_limit_rewrite) do
        original_model_output = {
          'response_parts' => [
            { 'text' => 'The first answer has more detail than this channel can accept.', 'citation_indexes' => [2] },
            { 'text' => 'The second answer also has more detail than this channel can accept.', 'citation_indexes' => [1] }
          ],
          'reasoning' => 'Used two FAQ results'
        }
        rewritten_model_output = {
          'response_parts' => [
            { 'text' => 'Short first answer.', 'citation_indexes' => [2] },
            { 'text' => 'Short second answer.', 'citation_indexes' => [1] }
          ],
          'reasoning' => 'Shortened both parts'
        }
        runner_context = {
          session_id: "#{account.id}_#{conversation.display_id}",
          state: { Captain::Assistant::CITATION_SOURCES_STATE_KEY => { 1 => 101, 2 => 202 } },
          conversation_history: [{ role: :assistant, content: original_model_output }]
        }
        runner_messages = [{ role: :assistant, content: original_model_output }]

        {
          original_run_result: Agents::RunResult.new(output: original_model_output, messages: runner_messages, context: runner_context),
          rewrite_run_result: Agents::RunResult.new(output: rewritten_model_output, messages: [], context: {}),
          citation_urls: {
            1 => 'https://help.example.com/first',
            2 => 'https://help.example.com/second'
          },
          runner_context: runner_context
        }
      end
      let(:mock_result) { channel_limit_rewrite[:original_run_result] }

      before do
        allow(assistant).to receive(:config).and_return('feature_citation' => true)
        allow(assistant).to receive(:customer_visible_citation_urls).and_return(channel_limit_rewrite[:citation_urls])
        allow(Captain::MessageLengthLimit).to receive(:for).with(conversation).and_return(140)
        # Text channels (SMS, WhatsApp) carry the sources in the message, so they count toward the limit.
        allow(Captain::Assistant::ResponseParts).to receive(:sources_format).and_return(:plain)
        allow(mock_runner).to receive(:run).and_return(mock_result, channel_limit_rewrite[:rewrite_run_result])
      end

      it 'reserves space for rendered citations and restores their original indexes' do
        original_response_parts = Captain::Assistant::ResponseParts.from_response(mock_result.output)
        original_customer_message = original_response_parts.customer_message_content(
          citation_urls: channel_limit_rewrite[:citation_urls], sources_format: :plain
        )
        citation_markup_length = original_customer_message.length - original_response_parts.plain_text.length
        response_text_limit = 140 - citation_markup_length

        expect(original_response_parts.plain_text.length).to be < 140
        expect(original_customer_message.length).to be > 140

        result = service.generate_response(message_history: message_history)

        expect(result['response_parts']).to eq(
          [
            { 'text' => 'Short first answer.', 'citation_indexes' => [2] },
            { 'text' => 'Short second answer.', 'citation_indexes' => [1] }
          ]
        )
        expect(channel_limit_rewrite[:runner_context][:conversation_history].last[:content]['response_parts']).to eq(result['response_parts'])
        expect(
          Captain::Assistant::ResponseParts.from_response(result).customer_message_content(
            citation_urls: channel_limit_rewrite[:citation_urls], sources_format: :plain
          ).length
        ).to be <= 140
        expect(mock_runner).to have_received(:run).with(
          include(
            "must be at most #{response_text_limit} characters",
            'Keep the same number and order of response parts',
            '"citation_indexes":[2]',
            '"citation_indexes":[1]'
          ),
          context: hash_including(state: channel_limit_rewrite[:runner_context][:state]),
          max_turns: 1
        )
        expect(mock_runner).not_to have_received(:run).with(include('help.example.com'), any_args)
      end

      it 'leaves the old follow-up behind, but not the decision to stay silent or how long to wait' do
        mock_result.output['if_quiet'] = { 'stay_silent' => true, 'text' => 'Anything else?', 'wait' => 'longer' }

        expect(service.generate_response(message_history: message_history)['if_quiet']).to eq('stay_silent' => true, 'wait' => 'longer')
      end

      it 'rejects a rewrite that changes the response part citation order' do
        channel_limit_rewrite[:rewrite_run_result].output['response_parts'].reverse!
        allow(ChatwootExceptionTracker).to receive(:new).and_return(
          instance_double(ChatwootExceptionTracker, capture_exception: true)
        )

        result = service.generate_response(message_history: message_history)

        expect(result['response']).to eq('conversation_handoff')
        expect(result['reasoning']).to eq('The assistant could not complete this request.')
      end
    end

    context 'when an error occurs' do
      let(:error) { StandardError.new('Test error') }

      before do
        allow(mock_runner).to receive(:run).and_raise(error)
        allow(ChatwootExceptionTracker).to receive(:new).and_return(
          instance_double(ChatwootExceptionTracker, capture_exception: true)
        )
      end

      it 'captures exception and returns error response' do
        expect(ChatwootExceptionTracker).to receive(:new).with(error, account: conversation.account)

        result = service.generate_response(message_history: message_history)

        expect(result).to eq({
                               'response' => 'conversation_handoff',
                               'response_parts' => [{ 'text' => 'conversation_handoff', 'citation_indexes' => [] }],
                               'reasoning' => 'The assistant could not complete this request.',
                               'error' => true,
                               'error_reason' => 'standard_error',
                               'handoff_tool_called' => false
                             })
      end

      it 'logs error details' do
        expect(Rails.logger).to receive(:error).with('[Captain V2] AgentRunnerService error: StandardError')
        expect(Rails.logger).to receive(:error).with(kind_of(String))

        service.generate_response(message_history: message_history)
      end

      it 'leaves last_run_result nil' do
        service.generate_response(message_history: message_history)

        expect(service.last_run_result).to be_nil
      end

      context 'when conversation is nil' do
        subject(:service) { described_class.new(assistant: assistant, conversation: nil) }

        it 'handles missing conversation gracefully' do
          expect(ChatwootExceptionTracker).to receive(:new).with(error, account: nil)

          result = service.generate_response(message_history: message_history)

          expect(result).to eq({
                                 'response' => 'conversation_handoff',
                                 'response_parts' => [{ 'text' => 'conversation_handoff', 'citation_indexes' => [] }],
                                 'reasoning' => 'The assistant could not complete this request.',
                                 'error' => true,
                                 'error_reason' => 'standard_error',
                                 'handoff_tool_called' => false
                               })
        end
      end

      context 'when HandoffTool fired before the runner errored' do
        # The stubbed runner never invokes the on_tool_complete callback, so we call
        # track_handoff_usage directly to simulate the flag being set before the raise.
        before do
          allow(mock_runner).to receive(:run) do
            service.send(:track_handoff_usage,
                         Captain::Tools::HandoffTool.new(assistant).name,
                         Captain::Tools::HandoffTool.new(assistant).name,
                         Struct.new(:context).new({}))
            raise error
          end
        end

        it 'surfaces handoff_tool_called in error_response so the job routes to the V2 path' do
          result = service.generate_response(message_history: message_history)

          expect(result).to eq({
                                 'response' => 'conversation_handoff',
                                 'response_parts' => [{ 'text' => 'conversation_handoff', 'citation_indexes' => [] }],
                                 'reasoning' => 'The assistant could not complete this request.',
                                 'error' => true,
                                 'error_reason' => 'standard_error',
                                 'handoff_tool_called' => true
                               })
        end
      end
    end
  end

  describe '#build_context' do
    subject(:service) { described_class.new(assistant: assistant, conversation: conversation) }

    it 'builds context with conversation history and state' do
      context = service.send(:build_context, message_history)

      expect(context).to include(
        conversation_history: array_including(
          { role: :user, content: 'Hello there', agent_name: nil },
          { role: :assistant, content: 'Hi! How can I help you?', agent_name: 'Assistant' }
        ),
        state: hash_including(
          account_id: account.id,
          assistant_id: assistant.id
        )
      )
    end

    it 'marks the first AI reply of a conversation so the agent can greet' do
      context = service.send(:build_context, [{ role: 'user', content: 'Hi' }])

      expect(context[:state][:first_ai_reply]).to be(true)
    end

    it 'asks the reply schema for a welcome only on the first reply with the AI greeting' do
      service.send(:build_context, [{ role: 'user', content: 'Hi' }])
      expect(service.send(:response_schema_for_runner)).not_to eq(Captain::ResponseSchema)

      service.send(:build_context, message_history)
      expect(service.send(:response_schema_for_runner)).to eq(Captain::ResponseSchema)
    end

    it 'lets the reply carry its own follow-up on schema v2, only in a website chat' do
      fields = -> { service.send(:response_schema_for_runner).new.to_json_schema.dig(:schema, :properties).keys }
      service.send(:build_context, message_history)

      with_modified_env(CAPTAIN_REPLY_SCHEMA_V2: 'on') do
        expect(fields.call).to include(:if_quiet)
        assistant.update!(config: assistant.config.merge('widget_attention_enabled' => false))
        expect(fields.call).not_to include(:if_quiet)
        assistant.update!(config: assistant.config.merge('widget_attention_enabled' => true))
        allow(conversation.inbox).to receive(:web_widget?).and_return(false)
        expect(fields.call).not_to include(:if_quiet)
      end
    end

    it 'does not greet again after an earlier reply' do
      expect(service.send(:build_context, message_history)[:state][:first_ai_reply]).to be(false)
    end

    it 'greets on the first reply even when an older setting turned the greeting off' do
      assistant.update!(config: assistant.config.merge('greeting_mode' => 'off'))

      expect(service.send(:build_context, [{ role: 'user', content: 'Hi' }])[:state][:first_ai_reply]).to be(true)
    end

    context 'when a campaign opened the conversation' do
      let(:campaign) { create(:campaign, account: account, title: 'Spring offer', message: 'Need help choosing?') }
      let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact, campaign: campaign) }

      it 'counts the opener as the greeting' do
        expect(service.send(:build_context, [{ role: 'user', content: 'Hi' }])[:state][:first_ai_reply]).to be(false)
      end
    end

    context 'with multimodal content' do
      let(:multimodal_content) do
        [
          { type: 'text', text: 'Can you help with this image?' },
          { type: 'image_url', image_url: { url: 'https://example.com/image.jpg' } }
        ]
      end

      let(:multimodal_message_history) do
        [{ role: 'user', content: multimodal_content }]
      end

      it 'preserves multimodal arrays in conversation history for image context retention' do
        context = service.send(:build_context, multimodal_message_history)

        expect(context[:conversation_history].first[:content]).to eq(multimodal_content)
      end
    end
  end

  describe '#extract_last_user_message' do
    subject(:service) { described_class.new(assistant: assistant, conversation: conversation) }

    it 'extracts the last user message' do
      result = service.send(:extract_last_user_message, message_history)

      expect(result).to eq('I need help with my account')
    end

    it 'returns multimodal content with image attachments for the runner input' do
      multimodal_message_history = [
        {
          role: 'user',
          content: [
            { type: 'text', text: 'Can you check this screenshot?' },
            { type: 'image_url', image_url: { url: 'https://example.com/image.jpg' } }
          ]
        }
      ]

      result = service.send(:extract_last_user_message, multimodal_message_history)

      expect(result).to be_a(RubyLLM::Content)
      expect(result.text).to eq('Can you check this screenshot?')
      expect(result.attachments.first.source.to_s).to eq('https://example.com/image.jpg')
    end
  end

  describe '#extract_text_from_content' do
    subject(:service) { described_class.new(assistant: assistant, conversation: conversation) }

    it 'extracts text from string content' do
      result = service.send(:extract_text_from_content, 'Simple text')

      expect(result).to eq('Simple text')
    end

    it 'extracts response from hash content' do
      content = { 'response' => 'Hash response' }
      result = service.send(:extract_text_from_content, content)

      expect(result).to eq('Hash response')
    end

    it 'joins structured response parts from hash content' do
      content = {
        'response_parts' => [
          { 'text' => 'First response part', 'citation_indexes' => [1] },
          { 'text' => 'Second response part', 'citation_indexes' => [] }
        ]
      }
      result = service.send(:extract_text_from_content, content)

      expect(result).to eq("First response part\n\nSecond response part")
    end

    it 'extracts text from multimodal array content' do
      content = [
        { type: 'text', text: 'First part' },
        { type: 'image_url', image_url: { url: 'image.jpg' } },
        { type: 'text', text: 'Second part' }
      ]

      result = service.send(:extract_text_from_content, content)

      expect(result).to eq('First part Second part')
    end
  end

  describe '#dynamic_trace_attributes' do
    subject(:service) { described_class.new(assistant: assistant, conversation: conversation) }

    it 'adds serialized trace input attributes when present in context' do
      context = {
        state: {
          account_id: account.id,
          assistant_id: assistant.id,
          conversation: { id: conversation.id, display_id: conversation.display_id }
        },
        captain_v2_trace_input: '[{"role":"user","content":[{"type":"image_url","image_url":{"url":"https://example.com/image.jpg"}}]}]'
      }
      context_wrapper = Struct.new(:context).new(context)

      attributes = service.send(:dynamic_trace_attributes, context_wrapper)

      expect(attributes['langfuse.trace.input']).to include('image_url')
      expect(attributes['langfuse.observation.input']).to include('image_url')
      expect(attributes['langfuse.user.id']).to eq(account.id.to_s)
    end
  end

  describe 'InstrumentationAttributeProvider' do
    subject(:provider) { Captain::Assistant::InstrumentationAttributeProvider.new(service) }

    let(:service) { described_class.new(assistant: assistant, conversation: conversation) }

    it 'delegates root trace attributes to the service' do
      context = {
        state: {
          account_id: account.id,
          assistant_id: assistant.id,
          conversation: { id: conversation.id, display_id: conversation.display_id }
        }
      }
      context_wrapper = Struct.new(:context).new(context)

      attributes = provider.call(context_wrapper)

      expect(attributes).to include(
        'langfuse.user.id' => account.id.to_s,
        'langfuse.trace.metadata.assistant_id' => assistant.id.to_s
      )
    end

    it 'marks final response generations for observation-level evaluators' do
      message = instance_double(RubyLLM::Message, tool_calls: {})

      attributes = provider.generation_attributes(nil, nil, message)

      expect(attributes['langfuse.observation.metadata.generation_stage']).to eq('final_response')
      expect(attributes).not_to have_key('langfuse.observation.metadata.discarded')
    end

    it 'marks a protected generation as not discarded when no newer message has arrived' do
      responding_to_message = create(:message, conversation: conversation, message_type: :incoming)
      runner_service = described_class.new(
        assistant: assistant,
        conversation: conversation,
        run_options: run_options(responding_to_message_id: responding_to_message.id)
      )
      attribute_provider = Captain::Assistant::InstrumentationAttributeProvider.new(runner_service)
      message = instance_double(RubyLLM::Message, tool_calls: {})

      attributes = attribute_provider.generation_attributes(nil, nil, message)

      expect(attributes['langfuse.observation.metadata.discarded']).to eq('false')
    end

    it 'marks tool call generations separately from final responses' do
      tool_call = instance_double(RubyLLM::ToolCall)
      message = instance_double(RubyLLM::Message, tool_calls: { 'call_1' => tool_call })

      attributes = provider.generation_attributes(nil, nil, message)

      expect(attributes['langfuse.observation.metadata.generation_stage']).to eq('tool_call')
    end

    it 'marks a generation as discarded when a newer message has arrived' do
      responding_to_message = create(:message, conversation: conversation, message_type: :incoming)
      runner_service = described_class.new(
        assistant: assistant,
        conversation: conversation,
        run_options: run_options(responding_to_message_id: responding_to_message.id)
      )
      attribute_provider = Captain::Assistant::InstrumentationAttributeProvider.new(runner_service)
      message = instance_double(RubyLLM::Message, tool_calls: {})
      create(:message, conversation: conversation, message_type: :incoming)

      attributes = attribute_provider.generation_attributes(nil, nil, message)

      expect(attributes['langfuse.observation.metadata.discarded']).to eq('true')
    end
  end

  describe '#build_state' do
    subject(:service) { described_class.new(assistant: assistant, conversation: conversation) }

    it 'builds state with assistant and account information' do
      state = service.send(:build_state)

      expect(state).to include(
        account_id: account.id,
        assistant_id: assistant.id,
        assistant_config: assistant.config
      )
    end

    it 'includes conversation attributes when conversation is present' do
      state = service.send(:build_state)

      expect(state[:conversation]).to include(
        id: conversation.id,
        inbox_id: inbox.id,
        contact_id: contact.id,
        status: conversation.status
      )
      expect(state[:channel_type]).to eq(inbox.channel_type)
    end

    it 'includes labels from a persisted conversation' do
      conversation.label_list.add('lang_en')
      conversation.save!
      conversation.reload

      state = service.send(:build_state)

      expect(state.dig(:conversation, :label_list)).to contain_exactly('lang_en')
    end

    it 'includes contact inbox attributes when conversation is present' do
      state = service.send(:build_state)

      expect(state[:contact_inbox]).to include(
        id: conversation.contact_inbox.id,
        hmac_verified: conversation.contact_inbox.hmac_verified
      )
    end

    it 'always includes contact attributes in state for tool access' do
      state = service.send(:build_state)

      expect(state[:contact]).to include(
        id: contact.id,
        name: contact.name,
        email: contact.email
      )
    end

    it 'does not include campaign when conversation has no campaign' do
      state = service.send(:build_state)

      expect(state).not_to have_key(:campaign)
    end

    context 'when conversation has a campaign' do
      let(:campaign) { create(:campaign, account: account, title: 'Summer Sale', message: 'Check out our deals!', description: 'Seasonal promo') }
      let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact, campaign: campaign) }

      it 'includes campaign attributes in state' do
        state = service.send(:build_state)

        expect(state[:campaign]).to include(
          id: campaign.id,
          title: 'Summer Sale',
          message: 'Check out our deals!',
          description: 'Seasonal promo'
        )
      end

      it 'only includes attributes defined in CAMPAIGN_STATE_ATTRIBUTES' do
        state = service.send(:build_state)

        expect(state[:campaign].keys).to match_array(described_class::CAMPAIGN_STATE_ATTRIBUTES)
      end
    end

    context 'when conversation is nil' do
      subject(:service) { described_class.new(assistant: assistant, conversation: nil) }

      it 'builds state without conversation and contact' do
        state = service.send(:build_state)

        expect(state).to include(
          account_id: account.id,
          assistant_id: assistant.id,
          assistant_config: assistant.config
        )
        expect(state).not_to have_key(:conversation)
        expect(state).not_to have_key(:contact)
        expect(state).not_to have_key(:campaign)
      end
    end
  end

  describe '#add_usage_metadata_callback' do
    it 'sets credit_used=false when handoff tool is used' do
      service = described_class.new(assistant: assistant, conversation: conversation)
      runner = instance_double(Agents::AgentRunner)
      tool_complete_callback = nil
      run_complete_callback = nil
      span_class = Class.new do
        def set_attribute(*); end
      end
      root_span = instance_double(span_class)
      context_wrapper = Struct.new(:context).new({ __otel_tracing: { root_span: root_span } })

      allow(ChatwootApp).to receive(:otel_enabled?).and_return(true)
      allow(runner).to receive(:on_tool_complete) do |&block|
        tool_complete_callback = block
        runner
      end
      allow(runner).to receive(:on_run_complete) do |&block|
        run_complete_callback = block
        runner
      end

      service.send(:add_usage_metadata_callback, runner)

      tool_complete_callback.call(Captain::Tools::HandoffTool.new(assistant).name, 'ok', context_wrapper)

      expect(root_span).to receive(:set_attribute).with('langfuse.trace.metadata.credit_used', 'false')
      run_complete_callback.call('assistant', nil, context_wrapper)
    end

    it 'registers handoff tracking callback when OTEL is disabled' do
      service = described_class.new(assistant: assistant, conversation: conversation)
      runner = instance_double(Agents::AgentRunner)
      tool_complete_callback = nil

      allow(ChatwootApp).to receive(:otel_enabled?).and_return(false)
      allow(runner).to receive(:on_tool_complete) do |&block|
        tool_complete_callback = block
        runner
      end
      allow(runner).to receive(:on_run_complete).and_return(runner)

      service.send(:add_usage_metadata_callback, runner)

      context_wrapper = Struct.new(:context).new({ state: { captain_v2_handoff_tool_completed: true } })

      expect(tool_complete_callback).not_to be_nil
      tool_complete_callback.call(Captain::Tools::HandoffTool.new(assistant).name, 'ok', context_wrapper)

      expect(context_wrapper.context[:captain_v2_handoff_tool_called]).to be true
      expect(service.handoff_completed?).to be true
    end

    it 'tracks discarded responses when OTEL is disabled' do
      responding_to_message = create(:message, conversation: conversation, message_type: :incoming)
      service = described_class.new(
        assistant: assistant,
        conversation: conversation,
        run_options: run_options(responding_to_message_id: responding_to_message.id)
      )
      runner = instance_double(Agents::AgentRunner)
      run_complete_callback = nil

      allow(ChatwootApp).to receive(:otel_enabled?).and_return(false)
      allow(runner).to receive(:on_tool_complete).and_return(runner)
      allow(runner).to receive(:on_run_complete) do |&block|
        run_complete_callback = block
        runner
      end

      service.send(:add_usage_metadata_callback, runner)
      create(:message, conversation: conversation, message_type: :incoming)
      run_complete_callback.call('assistant', nil, Struct.new(:context).new({}))

      expect(service.response_discarded?).to be true
    end

    it 'does not register a run callback when OTEL and burst protection are disabled' do
      service = described_class.new(assistant: assistant, conversation: conversation)
      runner = instance_double(Agents::AgentRunner)

      allow(ChatwootApp).to receive(:otel_enabled?).and_return(false)
      allow(runner).to receive(:on_tool_complete).and_return(runner)
      expect(runner).not_to receive(:on_run_complete)

      service.send(:add_usage_metadata_callback, runner)
    end

    it 'leaves final credit and discard metadata to the reply suggestion service' do
      service = described_class.new(
        assistant: assistant,
        conversation: conversation,
        run_options: run_options(source: described_class::REPLY_SUGGESTION_SOURCE)
      )
      runner = instance_double(Agents::AgentRunner)

      allow(ChatwootApp).to receive(:otel_enabled?).and_return(true)
      allow(runner).to receive(:on_tool_complete).and_return(runner)
      expect(runner).not_to receive(:on_run_complete)

      service.send(:add_usage_metadata_callback, runner)
    end

    it 'sets credit_used=true when handoff tool is not used' do
      service = described_class.new(assistant: assistant, conversation: conversation)
      runner = instance_double(Agents::AgentRunner)
      run_complete_callback = nil
      span_class = Class.new do
        def set_attribute(*); end
      end
      root_span = instance_double(span_class)
      context_wrapper = Struct.new(:context).new({ __otel_tracing: { root_span: root_span } })

      allow(ChatwootApp).to receive(:otel_enabled?).and_return(true)
      allow(runner).to receive(:on_tool_complete).and_return(runner)
      allow(runner).to receive(:on_run_complete) do |&block|
        run_complete_callback = block
        runner
      end

      service.send(:add_usage_metadata_callback, runner)

      expect(root_span).to receive(:set_attribute).with('langfuse.trace.metadata.credit_used', 'true')
      run_complete_callback.call('assistant', nil, context_wrapper)
    end

    it 'marks the trace discarded and does not use credit when a newer message arrived' do
      responding_to_message = create(:message, conversation: conversation, message_type: :incoming)
      service = described_class.new(
        assistant: assistant,
        conversation: conversation,
        run_options: run_options(responding_to_message_id: responding_to_message.id)
      )
      runner = instance_double(Agents::AgentRunner)
      run_complete_callback = nil
      span_class = Class.new do
        def set_attribute(*); end
      end
      root_span = instance_double(span_class)
      context_wrapper = Struct.new(:context).new({ __otel_tracing: { root_span: root_span } })

      allow(ChatwootApp).to receive(:otel_enabled?).and_return(true)
      allow(runner).to receive(:on_tool_complete).and_return(runner)
      allow(runner).to receive(:on_run_complete) do |&block|
        run_complete_callback = block
        runner
      end

      service.send(:add_usage_metadata_callback, runner)
      create(:message, conversation: conversation, message_type: :incoming)

      expect(root_span).to receive(:set_attribute).with('langfuse.trace.metadata.discarded', 'true')
      expect(root_span).to receive(:set_attribute).with('langfuse.trace.metadata.credit_used', 'false')
      run_complete_callback.call('assistant', nil, context_wrapper)

      expect(service.response_discarded?).to be true
    end
  end

  describe 'constants' do
    it 'defines conversation state attributes' do
      expect(described_class::CONVERSATION_STATE_ATTRIBUTES).to include(
        :id, :display_id, :inbox_id, :contact_id, :status, :priority
      )
    end

    it 'defines contact state attributes' do
      expect(described_class::CONTACT_STATE_ATTRIBUTES).to include(
        :id, :name, :email, :phone_number, :identifier, :contact_type
      )
    end

    it 'defines campaign state attributes' do
      expect(described_class::CAMPAIGN_STATE_ATTRIBUTES).to include(
        :id, :title, :message, :campaign_type, :description
      )
    end
  end
end
