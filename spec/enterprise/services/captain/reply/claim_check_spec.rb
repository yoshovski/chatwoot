require 'rails_helper'

RSpec.describe Captain::Reply::ClaimCheck do
  let(:assistant) { create(:captain_assistant) }
  let(:conversation) { create(:conversation, account: assistant.account) }
  let(:model) { instance_double(Captain::Assistant::DecisionModel) }
  let(:states) { [] }
  let(:response) { { 'response_parts' => [{ 'text' => 'Die Erstattung ist bestätigt.', 'citation_indexes' => [] }] } }
  let(:policy) { Captain::ReplyPolicy.new(assistant) }

  before do
    allow(Captain::Assistant::DecisionModel).to receive_messages(new: model, on?: true)
    conversation.contact.update!(email: nil)
  end

  def check(answer, state: {}, messages: [], **)
    allow(model).to receive(:decide) { |_stage, _questions, asked| (states << asked) && answer }
    described_class.new(assistant, conversation).perform(response, Agents::RunResult.new(context: { state: state }, messages: messages), **)
    response
  end

  it 'leaves its answer on the response, for the policy to read' do
    expect(check({ 'false_claim' => false })).to include('false_claim' => false)
    expect(states.first).to eq(assistant_message: 'Die Erstattung ist bestätigt.', really_happened: described_class::NOTHING)

    expect(policy.enforce!(response, {})).not_to have_key('reply_replaced')
    expect(policy.deliverable?([{ content: 'Die Erstattung ist bestätigt.' }], response, {})).to be(true)
  end

  it 'has a false claim replaced, also one that no word list knows' do
    response['response_parts'].first['text'] = 'Възстановихме ви сумата.'
    check({ 'false_claim' => true })

    expect(policy.enforce!(response, {})).to include('reply_replaced' => true, 'false_claim' => false)
  end

  it 'still withholds what the rules of the business keep back' do
    assistant.update!(config: { 'reply_policy' => { 'hide_prices' => true } })
    response['response_parts'].first['text'] = 'Das kostet 49 EUR.'
    check({ 'false_claim' => false })

    expect(Captain::ReplyPolicy.new(assistant).enforce!(response, {})).to include('reply_replaced' => true)
  end

  it 'leaves the word lists in charge without an answer' do
    expect(check(nil)).not_to have_key('false_claim')
    expect(policy.enforce!(response, {})).to include('reply_replaced' => true)
  end

  it 'drops only the follow-up when that is what claims too much' do
    response['if_quiet'] = { 'stay_silent' => false, 'text' => 'Възстановихме ви сумата.', 'wait' => 'usual' }
    check({ 'false_claim' => false, 'false_follow_up' => true })

    expect(states.first).to include(follow_up_message: 'Възстановихме ви сумата.')
    expect(response).to include('false_claim' => false, 'if_quiet' => { 'stay_silent' => false, 'wait' => 'usual' })
  end

  it 'tells what really happened, now and earlier' do
    Captain::Conversation::Summary.new(conversation.reload).record_action!(title: 'Book a table', outcome: 'done')
    conversation.contact.update!(email: 'visitor@example.com')
    check({ 'false_claim' => false }, state: { captain_v2_handoff_tool_completed: true }, messages: [
            { role: :assistant, content: '', tool_calls: [{ id: '1', name: 'captain--tools--faq_lookup' }, { id: '2', name: 'custom_change_address' }] },
            { role: :tool, content: 'Opening hours', tool_call_id: '1' }, { role: :tool, content: 'Address changed', tool_call_id: '2' }
          ])

    happened = states.first[:really_happened]
    expect(happened).to include('The team was told', 'were saved for the team', 'Book a table: done',
                                'Tool custom_change_address answered: Address changed')
    expect(happened).not_to include('Opening hours')
  end
end
