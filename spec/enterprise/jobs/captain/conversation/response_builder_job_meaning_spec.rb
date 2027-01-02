require 'rails_helper'

# What the decision about the visitor's message changes in a turn. Without one, response_builder_job_spec.rb applies.
RSpec.describe Captain::Conversation::ResponseBuilderJob, type: :job do
  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:inbox) { create(:inbox, account: account, channel: create(:channel_widget, account: account)) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, status: :pending) }
  let(:runner) do
    instance_double(Captain::Assistant::AgentRunnerService, last_run_result: nil, handoff_completed?: false, response_discarded?: false)
  end
  let(:response) { { 'response' => 'Yes, 49 dollars.', 'response_parts' => [{ 'text' => 'Yes, 49 dollars.', 'citation_indexes' => [] }] } }
  let(:replies) { conversation.messages.outgoing.where(private: false).reorder(:id) }

  before do
    account.enable_features!('captain_integration_v2')
    create(:captain_inbox, captain_assistant: assistant, inbox: inbox)
    allow(Captain::Assistant::AgentRunnerService).to receive(:new).and_return(runner)
    allow(runner).to receive(:generate_response) { response }
  end

  def turn(text, **decision)
    meaning = instance_double(Captain::Conversation::VisitorMeaning, decide: decision.presence&.stringify_keys)
    allow(Captain::Conversation::VisitorMeaning).to receive(:new).and_return(meaning)
    message = create(:message, conversation: conversation, message_type: :incoming, sender: conversation.contact, content: text)
    described_class.perform_now(conversation, assistant, message.id)
    replies.last.additional_attributes['captain_attention_intent']
  end

  it 'answers words that only look like a request for a person' do
    turn('I need a representative sample of photos', person: false, refusal: false, done: false)

    expect(replies.pluck(:content)).to eq(['Yes, 49 dollars.'])
    expect(conversation.reload).to be_pending
  end

  it 'calls a colleague in a language that no word list knows' do
    turn('Искам да говоря с човек', person: true, refusal: false, done: false)

    expect(conversation.reload).to be_open
    expect(runner).not_to have_received(:generate_response)
  end

  it 'lets what the visitor said and the rules decide about silence, not the model that wrote the reply' do
    response['if_quiet'] = { 'stay_silent' => true, 'text' => '', 'wait' => 'usual' }
    expect(turn('how much is it?', person: false, refusal: false, done: false, quiet_rule: false)).to eq('answer_complete')
    expect(turn('thanks, bye', person: false, refusal: false, done: true, quiet_rule: false)).to eq('none')

    response['if_quiet'] = { 'stay_silent' => false, 'text' => 'Shall I show you a smaller one?', 'wait' => 'usual' }
    expect(turn('how much is it?', person: false, refusal: false, done: false, quiet_rule: true)).to eq('none')
  end

  it 'keeps the silence of the writer for rules that only the writer has read' do
    response['if_quiet'] = { 'stay_silent' => true, 'text' => '', 'wait' => 'usual' }
    expect(turn('how much is it?', person: false, refusal: false, done: false)).to eq('none')

    response['agent_name'] = "#{Captain::Scenario::HANDOFF_KEY_PREFIX}returns"
    expect(turn('I want to return it', person: false, refusal: false, done: false, quiet_rule: false)).to eq('none')
  end

  it 'leaves everything as it was without a decision' do
    response['if_quiet'] = { 'stay_silent' => true, 'text' => '', 'wait' => 'usual' }
    expect(turn('how much is it?')).to eq('none')

    turn('Let me talk to a human')
    expect(conversation.reload).to be_open
  end
end
