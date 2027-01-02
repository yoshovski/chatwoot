require 'rails_helper'

RSpec.describe Captain::Conversation::HandoffCheck do
  let(:conversation) { create(:conversation, status: :pending) }
  let(:assistant) { create(:captain_assistant, account: conversation.account) }
  let(:message) do
    create(:message, conversation: conversation, message_type: :incoming, sender: conversation.contact, content: 'which battery fits?')
  end
  let(:model) { instance_double(Captain::Assistant::DecisionModel) }
  let(:check) { described_class.new(assistant, conversation, message.id) }
  let(:states) { [] }

  before { allow(Captain::Assistant::DecisionModel).to receive_messages(new: model, on?: true) }

  def decides(answer)
    allow(model).to(receive(:decide) do |_stage, _questions, state|
      (states << state) && (answer.nil? ? nil : { 'needed' => answer })
    end)
  end

  it 'asks with the message, the reason and every rule that can want a person' do
    assistant.update!(guardrails: ['Be kind'], config: assistant.config.merge(
      'limits' => [{ 'cannot' => 'issue refunds', 'offer' => 'handoff' }], 'handoff_rules' => ['Pass school licences to the team']
    ))
    decides(false)

    expect(check.needed?('Confirm the battery')).to be(false)
    expect(states.first).to include(visitor_message: 'which battery fits?', handoff_reason: 'Confirm the battery')
    expect(states.first[:business_rules].lines.map(&:chomp)).to eq(['Pass school licences to the team', "The assistant can't issue refunds.",
                                                                    'Be kind'])
  end

  it 'lets the assistant call a colleague when nothing decides against it' do
    decides(nil)
    expect(check.needed?('Confirm the battery')).to be(true)
    decides(false)
    expect(check.needed?('long ' * 2000)).to be(true)
    expect(described_class.new(assistant, conversation, nil).needed?('x')).to be(true)
  end

  it 'looks only at direct answers that call a colleague' do
    decides(false)
    result = ->(**output) { Agents::RunResult.new(output: output.stringify_keys) }
    parts = [{ 'text' => 'The SB4 fits.', 'citation_indexes' => [] }]

    kept = result.call(response_parts: parts, handoff_requested: false)
    expect(check.keep(nil)).to be_nil
    expect(check.keep(kept)).to be(kept)
    expect(states).to be_empty
    expect(check.keep(result.call(response_parts: parts, handoff_requested: true))).to be_nil

    conversation.update!(status: :open)
    waiting = result.call(response_parts: parts, handoff_requested: true)
    expect(described_class.new(assistant, conversation, message.id).keep(waiting)).to be(waiting)
  end
end
