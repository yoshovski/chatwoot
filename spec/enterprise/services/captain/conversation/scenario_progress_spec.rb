require 'rails_helper'

RSpec.describe Captain::Conversation::ScenarioProgress do
  let(:assistant) { create(:captain_assistant) }
  let(:account) { assistant.account }
  let(:conversation) { create(:conversation, account: account, contact: create(:contact, account: account, email: nil)) }
  let(:scenario) { create(:captain_scenario, account: account, assistant: assistant) }
  let(:step) { { 'scenario_id' => scenario.id, 'field' => 'email', 'locale' => 'en', 'question' => 'Which email should we use?' } }
  let(:context) { { current_agent: scenario.handoff_key, state: {} } }
  let(:progress) { described_class.new(assistant, conversation) }

  before { assistant.update!(config: { 'reply_policy' => { 'scenario_steps' => [step] } }) }

  it 'answers a side question while keeping a required field, then advances only on a server record' do
    response = { 'response' => 'Open on Mondays.', 'email' => 'invented@example.test' }
    progress.apply!(response, context)
    expect(response.dig('follow_up', 'text')).to eq(step['question'])
    expect(response.dig(described_class::KEY, 'remaining')).to eq(['email'])
    expect(response['response']).to eq('Open on Mondays.')
    conversation.contact.update!(email: 'guest@example.test')
    result = {}
    progress.apply!(result, context)
    expect(result.dig(described_class::KEY, 'validated')).to eq(['email'])
    expect(result).not_to have_key('follow_up')
  end

  it 'resets on a policy change, disablement or explicit exit' do
    output = {}
    progress.apply!(output, context)
    last = { role: :assistant, agent_name: scenario.handoff_key, scenario_progress: output.fetch(described_class::KEY) }
    expect(progress.restore!([last.dup], 'Is it ready?')).to be_nil
    expect(progress.restore!([last.dup], 'Start over')).to eq(:reset)
    scenario.update!(instruction: 'A new flow')
    expect(progress.restore!([last.dup], 'Is it ready?')).to eq(:reset)
    scenario.update!(enabled: false)
    expect(progress.restore!([last.dup], 'Continue')).to eq(:reset)
  end

  def checkpoint
    result = {}
    progress.apply!(result, context)
    { role: :assistant, agent_name: scenario.handoff_key, scenario_progress: result.fetch(described_class::KEY) }
  end

  def pause
    expect(progress.restore!([checkpoint], 'Otro tema')).to eq(:reset)
    result = {}
    progress.apply!(result, { current_agent: assistant.agent_name })
    { role: :assistant, agent_name: assistant.agent_name, scenario_progress: result.fetch(described_class::KEY) }
  end

  it 'resumes across deliveries and rechecks the current record instead of copying prior answers' do
    saved = pause
    expect(saved.dig(:scenario_progress, 'paused')).to be(true)
    another = described_class.new(assistant, conversation)
    expect(another.restore!([saved.dup], 'When do you open?')).to eq(:reset)
    reply = {}
    another.apply!(reply, { current_agent: assistant.agent_name })
    expect(reply.fetch(described_class::KEY)).to eq(saved[:scenario_progress])
    expect(reply).not_to have_key('follow_up')
    conversation.contact.update!(email: 'guest@example.test')
    expect(progress.restore!([saved], 'Fortsetzen!')).to eq(:resumed)
    expect(saved[:agent_name]).to eq(scenario.handoff_key)
    expect(checkpoint.dig(:scenario_progress, 'remaining')).to be_empty
  end

  it 'drops a paused step on cancellation, refusal, retirement or a later human message' do
    saved = pause
    expect(progress.restore!([saved.dup], 'Ricomincia')).to eq(:reset)
    expect(progress.restore!([saved.dup, { role: :assistant }], 'Resume')).to eq(:reset)
    create(:message, conversation: conversation, account: account, inbox: conversation.inbox,
                     sender: conversation.contact, message_type: :incoming, content: 'Chat only')
    expect(progress.restore!([saved.dup], 'Resume')).to eq(:reset)
    assistant.update!(config: {})
    expect(described_class.new(assistant, conversation).restore!([saved.dup], 'Resume')).to eq(:reset)
  end

  it 'rejects stale, mismatched and model-supplied state and never carries it through a handoff' do
    saved = pause
    result = { described_class::KEY => saved[:scenario_progress], 'handoff_requested' => true }
    progress.apply!(result, context)
    expect(result).not_to have_key(described_class::KEY)
    saved[:scenario_progress]['id'] += 1000
    expect(progress.restore!([saved], 'Resume')).to eq(:reset)
    current = checkpoint
    assistant.update!(config: {})
    expect(described_class.new(assistant, conversation).restore!([current], 'Hello')).to eq(:reset)
  end
end
