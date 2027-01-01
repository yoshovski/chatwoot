require 'rails_helper'

RSpec.describe Captain::Conversation::CheckInService do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let(:service) { described_class.new(conversation: conversation, assistant: assistant) }
  let(:chat) { instance_double(RubyLLM::Chat) }

  before do
    create(:message, conversation: conversation, account: account, inbox: inbox, content: 'Can I export my invoices?')
    create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :outgoing, sender: assistant,
                     content: 'Yes, from Billing > Invoices. Do you need them as CSV or PDF?')
    allow(Captain::Assistant::TieredLlmClient).to receive(:chat).and_return(chat)
    allow(chat).to receive_messages(with_schema: chat, with_params: chat, with_instructions: chat)
  end

  def reply(content) = instance_double(RubyLLM::Message, content: content)

  it 'writes the check-in from the recent messages without a greeting or new information' do
    allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'text' => 'Would CSV or PDF suit you better?' }))

    expect(service.perform).to eq('Would CSV or PDF suit you better?')
    expect(described_class::INSTRUCTIONS).to include('No greeting, no new information')
    expect(Captain::Assistant::TieredLlmClient).to have_received(:generate) do |stage, _assistant, _chat, input|
      expect(stage).to eq('check_in')
      expect(JSON.parse(input)['messages'].pluck('role')).to eq(%w[user assistant])
    end
    expect(Captain::Assistant::TieredLlmClient).to have_received(:chat)
      .with(account_id: account.id, model: 'knowledge-answer', timeout: Captain::Behaviour::CHECK_IN_TIMEOUT_SECONDS)
  end

  it 'falls back to the fixed check-in when the model fails' do
    allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_raise(Faraday::TimeoutError)

    expect(service.perform).to eq('Is there anything else I can help you with?')
  end

  it 'falls back when the check-in is longer than the cap' do
    allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'text' => 'a' * 201 }))

    expect(service.perform).to eq('Is there anything else I can help you with?')
  end

  it 'falls back on empty or invalid output' do
    allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'text' => ' ' }), reply('not json'))

    expect([service.perform, service.perform]).to all(eq('Is there anything else I can help you with?'))
  end

  it 'writes a scheduled follow-up from its brief' do
    allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'text' => 'Did the plan comparison help?' }))

    result = described_class.new(conversation: conversation, assistant: assistant, brief: 'Ask if the plan comparison helped').perform

    expect(result).to eq('Did the plan comparison help?')
    expect(chat).to have_received(:with_instructions).with(include('that does this: Ask if the plan comparison helped'))
  end

  describe 'with business rules' do
    before { assistant.update!(response_guidelines: ['Never message a visitor who went quiet.'], guardrails: ['No medical advice.']) }

    it 'shows them to the writer, with the time that passed' do
      conversation.messages.outgoing.last.update!(created_at: 40.minutes.ago)
      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'stay_silent' => false, 'text' => 'Need a hand?' }))

      expect(service.perform).to eq('Need a hand?')
      expect(chat).to have_received(:with_instructions)
        .with(include('- Never message a visitor who went quiet.', '- No medical advice.', '40 minutes ago', 'stay_silent'))
    end

    it 'sends nothing when a rule asks for silence, or when nobody could check them' do
      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'stay_silent' => true, 'text' => 'Need a hand?' }))
      expect(service.payload).to be_nil
      expect(service.perform).to be_nil

      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_raise(Faraday::TimeoutError)
      expect(service.payload).to be_nil
      expect(service).not_to be_silenced
    end

    it 'still sends the fixed line when the rules allow a message but its text is unusable' do
      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'stay_silent' => false, 'text' => 'a' * 201 }))
      expect(service.perform).to eq('Is there anything else I can help you with?')
    end

    it 'leaves out a rule for a customer group the visitor is not in' do
      segment = create(:custom_filter, account: account, filter_type: :contact, user: create(:user, account: account), query: {
                         payload: [{ attribute_key: 'email', filter_operator: 'equal_to', values: ['vip@example.com'], query_operator: nil }]
                       })
      rule = 'Never message a visitor who went quiet.'
      assistant.update!(config: assistant.config.merge('rule_segments' => { 'response_guidelines' => { rule => "custom:#{segment.id}" } }))
      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'stay_silent' => false, 'text' => 'Need a hand?' }))

      service.perform
      expect(chat).to have_received(:with_instructions).with(include('- No medical advice.').and(satisfy { |text| text.exclude?(rule) }))
    end

    it 'knows the steps of the scenario that wrote the last reply' do
      scenario = create(:captain_scenario, assistant: assistant, account: account, enabled: true, instruction: 'After the quote, do not write again.')
      last = conversation.messages.outgoing.last
      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'stay_silent' => true, 'text' => '' }))

      # A handoff reply keeps the scenario under its own key.
      %w[agent_name captain_scenario_agent].each do |key|
        last.update!(additional_attributes: { key => scenario.handoff_key })
        writer = described_class.new(conversation: conversation, assistant: assistant)
        expect(writer.payload).to be_nil
        expect(writer).to be_silenced
      end
      expect(chat).to have_received(:with_instructions).with(include('After the quote, do not write again.')).twice
    end

    it 'counts an answer without content as a failed call' do
      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply(nil))
      expect(service.payload).to be_nil
      expect(service).not_to be_silenced
    end

    it 'always sends what the business scheduled itself' do
      scheduled = described_class.new(conversation: conversation, assistant: assistant, brief: 'Ask if the plan comparison helped')
      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'text' => 'Did it help?' }))

      expect(scheduled.perform).to eq('Did it help?')
      expect(chat).to have_received(:with_schema).with(satisfy { |schema| schema[:schema][:properties].keys.map(&:to_s).exclude?('stay_silent') })
      expect(chat).to have_received(:with_instructions).with(include('scheduled this message itself'))
      expect(chat).to have_received(:with_instructions).with(include('- No medical advice.').and(satisfy { |text| text.exclude?('set stay_silent') }))
    end
  end

  describe 'the widget check-in' do
    let(:widget_service) { described_class.new(conversation: conversation, assistant: assistant, widget: true) }

    it 'writes a line that fits the conversation, with next-step buttons' do
      assistant.update!(config: { 'suggested_replies' => true })
      output = { 'text' => 'Want a quick guide to exporting them as CSV?',
                 'suggested_replies' => [{ 'label' => 'CSV guide', 'message' => 'How do I export invoices as CSV?' }] }
      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply(output))

      expect(widget_service.generated).to eq(text: output['text'], suggested_replies: output['suggested_replies'])
      expect(chat).to have_received(:with_instructions).with(include('fits this conversation').and(include('At most 119 characters')))
    end

    it 'falls back to the fixed line when the model fails or writes too much' do
      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'text' => 'a' * 121 }))
      expect(widget_service.payload).to eq(text: 'Is there anything else I can help you with?', suggested_replies: [])

      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_raise(Faraday::TimeoutError)
      expect(widget_service.payload[:text]).to eq('Is there anything else I can help you with?')
    end

    it 'may name a product with a number from the chat, but no number of its own' do
      create(:message, conversation: conversation, account: account, inbox: inbox, content: 'I fly the Mavic 3 for €4,950.')
      { 'Shall we look at batteries for the Mavic 3?' => true, 'Want the Mavic 3 for €4,950?' => true,
        'Want to see the Mavic 4?' => false, 'Want the Mavic 3 for €4,900?' => false }.each do |text, allowed|
        allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'text' => text }))
        expect(widget_service.generated.present?).to be(allowed), text
      end
    end

    it 'does not press a visitor who left the contact form empty, also when they asked something else since' do
      allow(Captain::Assistant::TieredLlmClient).to receive(:generate).and_return(reply({ 'text' => 'Anything else about your invoices?' }))
      widget_service.generated
      expect(chat).not_to have_received(:with_instructions).with(include('contact form'))

      create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :outgoing, sender: assistant,
                       content: 'Please share your contact details.', content_type: 'form',
                       content_attributes: { type: 'contact_capture', items: [{ name: 'email' }] })
      widget_service.generated
      create(:message, conversation: conversation, account: account, inbox: inbox, content: 'Do you have batteries?')
      create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :outgoing, sender: assistant, content: 'Yes, we do.')
      widget_service.generated
      expect(chat).to have_received(:with_instructions).with(include('do not ask for their details')).twice
    end
  end
end
