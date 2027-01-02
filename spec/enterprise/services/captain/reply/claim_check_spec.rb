require 'rails_helper'

RSpec.describe Captain::Reply::ClaimCheck do
  let(:assistant) { create(:captain_assistant) }
  let(:model) { instance_double(Captain::Assistant::DecisionModel) }
  let(:states) { [] }
  let(:response) do
    { 'response_parts' => [{ 'text' => 'Die Erstattung ist bestätigt.', 'citation_indexes' => [] }], 'follow_up' => { 'text' => 'Noch etwas?' } }
  end

  before { allow(Captain::Assistant::DecisionModel).to receive(:new).and_return(model) }

  def check(answer, context = {}, **)
    allow(model).to receive(:decide) { |_stage, _questions, state| (states << state) && answer }
    described_class.new(assistant).perform(response, context, **)
    response
  end

  it 'leaves its answer on the response, for the policy to read' do
    expect(check({ 'false_claim' => false })).to include('false_claim' => false)
    expect(states.first).to eq(assistant_message: "Die Erstattung ist bestätigt.\n\nNoch etwas?", really_happened: described_class::NOTHING)

    policy = Captain::ReplyPolicy.new(assistant)
    expect(policy.enforce!(response, {})).not_to have_key('reply_replaced')
    expect(policy.deliverable?([{ content: 'Die Erstattung ist bestätigt.' }], response, {})).to be(true)
  end

  it 'has a false claim replaced, also one that no word list knows' do
    response['response_parts'].first['text'] = 'Възстановихме ви сумата.'
    check({ 'false_claim' => true })

    expect(Captain::ReplyPolicy.new(assistant).enforce!(response, {})).to include('reply_replaced' => true, 'false_claim' => false)
  end

  it 'leaves the word lists in charge without an answer' do
    expect(check(nil)).not_to have_key('false_claim')
    expect(Captain::ReplyPolicy.new(assistant).enforce!(response, {})).to include('reply_replaced' => true)
  end

  it 'tells what really happened in this run' do
    check({ 'false_claim' => false }, { state: { lead_summary_saved_this_run: true, captain_v2_order: { name: '#1' } } }, team_told: true)

    expect(states.first[:really_happened].lines.size).to eq(3)
    expect(states.first[:really_happened]).to include('The team was told', 'were saved for the team', 'comes from the shop')
  end
end
