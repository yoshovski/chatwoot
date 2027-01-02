require 'rails_helper'

RSpec.describe Captain::Assistant::TurnSignals do
  let(:conversation) { create(:conversation) }
  let(:history) { [{ role: :user, content: 'Hello' }, { role: :assistant, content: 'Hi! What are you looking for?' }] }

  def signals(message, entries: history, **) = described_class.new(conversation: conversation, history: entries, message: message, **).to_h

  def say(type, at:)
    create(:message, conversation: conversation, account: conversation.account, inbox: conversation.inbox, message_type: type, created_at: at)
  end

  it 'has nothing to say before the first reply' do
    expect(signals('hello', entries: [])).to eq({})
    expect(signals('hello', entries: [{ role: :user, content: 'hello' }])).to eq({})
  end

  it 'notices the same message sent again, whatever its case and punctuation' do
    expect(signals('hello??')).to eq(in_progress: true, repeated_message: true)
    expect(signals('a tent')).to eq(in_progress: true)
    expect(signals('👋', entries: [{ role: :user, content: '👍' }, history.last])).to eq(in_progress: true)
  end

  it 'knows from the decision about the message that a suggestion did not help' do
    message = say(:incoming, at: 1.minute.ago)
    message.update!(additional_attributes: { 'captain_meaning' => { 'advice_failed' => true } })

    expect(signals('geht trotzdem nicht', responding_to_message_id: message.id)).to eq(in_progress: true, advice_failed: true)
    prompt = Captain::PromptRenderer.render('snippets/turn_signals', { turn: { in_progress: true, advice_failed: true } })
    expect(prompt).to include("Don't suggest it again")
  end

  it 'takes the same short answer to two questions as two answers' do
    ['yes', 'done', '2', 'ok thanks'].each do |answer|
      entries = [{ role: :user, content: answer }, { role: :assistant, content: 'And for two people?' }]
      expect(signals(answer, entries: entries)).to eq(in_progress: true)
    end
  end

  it 'does not count a message sent twice before any reply' do
    entries = [*history, { role: :user, content: 'do you have tents for four' }]
    expect(signals('do you have tents for four', entries: entries)).to eq(in_progress: true)
  end

  it 'says how long the visitor was away, and nothing in a running chat' do
    say(:outgoing, at: 3.hours.ago)
    current = say(:incoming, at: 1.hour.ago)
    expect(signals('still there?', responding_to_message_id: current.id)).to include(pause: 'about 2 hours')

    say(:outgoing, at: 50.minutes.ago)
    expect(signals('ok', responding_to_message_id: say(:incoming, at: 45.minutes.ago).id)).not_to have_key(:pause)
  end

  it 'counts the break until a button was clicked, not until the last typed message' do
    say(:outgoing, at: 5.hours.ago)
    say(:incoming, at: 2.hours.ago)
    buttons = say(:outgoing, at: 119.minutes.ago)
    buttons.update_columns(updated_at: 118.minutes.ago) # rubocop:disable Rails/SkipsModelValidations
    expect(signals('Hiking', responding_to_message_id: buttons.id)).not_to have_key(:pause)

    buttons.update_columns(updated_at: 1.minute.ago) # rubocop:disable Rails/SkipsModelValidations
    expect(signals('Hiking', responding_to_message_id: buttons.id)).to include(pause: 'about 2 hours')
  end

  it 'quotes the earlier message the visitor replied to, never a private note' do
    quoted = say(:outgoing, at: 5.minutes.ago)
    quoted.update!(content: 'Do you camp in summer?')
    reply = say(:incoming, at: 1.minute.ago)
    reply.update!(content_attributes: { in_reply_to: quoted.id })
    expect(signals('yes', responding_to_message_id: reply.id)).to include(replying_to: 'Do you camp in summer?')

    quoted.update!(private: true)
    expect(signals('yes', responding_to_message_id: reply.id)).not_to have_key(:replying_to)
  end
end
