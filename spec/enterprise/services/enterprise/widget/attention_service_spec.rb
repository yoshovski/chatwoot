require 'rails_helper'

RSpec.describe Widget::AttentionService do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, status: :pending) }
  let(:contact_inbox) { conversation.contact_inbox }

  let(:check_in_writer) { instance_double(Captain::Conversation::CheckInService, generated: { text: 'Anything else about tents?' }) }

  before do
    account.enable_features!('captain_integration_v2')
    create(:captain_inbox, inbox: inbox, captain_assistant: assistant)
    allow(Captain::Conversation::CheckInService).to receive(:new).and_return(check_in_writer)
  end

  def service(for_conversation = conversation) = described_class.new(contact_inbox: contact_inbox, conversation: for_conversation)

  def exchange(intent, at: 1.minute.ago, in_conversation: conversation)
    create(:message, conversation: in_conversation, account: account, inbox: inbox, message_type: :incoming,
                     sender: in_conversation.contact, created_at: at - 5.seconds)
    create(:message, conversation: in_conversation, account: account, inbox: inbox, message_type: :outgoing, sender: assistant,
                     created_at: at, additional_attributes: { 'captain_reply_id' => SecureRandom.uuid, 'captain_reply_final' => true,
                                                              'captain_attention_intent' => intent })
  end

  # The follow-up the service posted for this claim, or nil. The widget gets it like any other message.
  def follow_up(kind, reply, for_conversation = conversation)
    before = for_conversation.messages.maximum(:id)
    expect(service(for_conversation).perform(kind: kind, message_id: reply.id)).to be_nil
    for_conversation.messages.outgoing.find_by('id > ?', before)
  end

  it 'posts a check-in once the answer is complete and quiet long enough' do
    expect(follow_up('check_in', exchange('answer_complete'))).to have_attributes(
      content: 'Anything else about tents?', content_type: 'text', sender: assistant, private: false
    )
  end

  it 'adds the check-in the assistant wrote for this conversation' do
    assistant.update!(config: { 'suggested_replies' => true })
    reply = exchange('answer_complete')
    allow(check_in_writer).to receive(:generated).and_return(
      text: 'Want help choosing a battery?',
      suggested_replies: [{ 'label' => 'Battery options', 'message' => 'Which batteries fit?' }, { 'label' => ' ' }]
    )

    message = follow_up('check_in', reply)
    expect(message.content).to eq('Want help choosing a battery?')
    expect(message.content_attributes['items']).to eq([{ 'title' => 'Battery options', 'value' => 'Which batteries fit?' }])
    message.update!(content_attributes: message.content_attributes.merge('submitted_values' => message.content_attributes['items']))
    expect(message.selected_option_text).to eq('Which batteries fit?')
    expect(Captain::Conversation::CheckInService).to have_received(:new).with(conversation: conversation, assistant: assistant, widget: true)
  end

  it 'says nothing when the assistant could not write a check-in' do
    allow(check_in_writer).to receive(:generated).and_raise(RubyLLM::ConfigurationError)
    expect(follow_up('check_in', exchange('answer_complete'))).to be_nil
  end

  it 'keeps the follow-up out of emails, the waiting time and the sweep that sends lead offers' do
    reply = exchange('answer_complete')
    conversation.update!(waiting_since: 5.minutes.ago)
    message = follow_up('check_in', reply)
    state = Captain::Conversation::CheckInState.new(conversation: conversation.reload, assistant: assistant)

    expect(message).not_to be_email_notifiable_message
    expect(conversation.waiting_since).to be_present
    expect(state).not_to be_checked_in_this_quiet_period
  end

  # An unanswered check-in never keeps a chat from being resolved; an unanswered question of the assistant does.
  { 'check_in' => ['answer_complete', true], 'question' => ['awaiting_answer', false] }.each do |kind, (intent, unanswered)|
    it "#{unanswered ? 'counts' : 'does not count'} as an unanswered check-in after a reply with #{intent}" do
      reply = exchange(intent)
      reply.update!(additional_attributes: reply.additional_attributes.merge('captain_if_quiet' => { 'text' => 'Summer or winter?' }))
      expect(follow_up(kind, reply)).to be_present

      state = Captain::Conversation::CheckInState.new(conversation: conversation.reload, assistant: assistant)
      expect(state.unanswered_check_in?).to be(unanswered)
    end
  end

  it 'moves the open buttons along, with the full question they send' do
    buttons = { items: [{ title: 'Monthly', value: 'I am on the monthly plan.' }], submit_value: true }
    reply = exchange('awaiting_answer')
    reply.update!(content_type: :input_select, content_attributes: buttons,
                  additional_attributes: reply.additional_attributes.merge('captain_if_quiet' => { 'text' => 'Monthly or yearly?' }))

    expect(follow_up('question', reply)).to have_attributes(content_type: 'input_select', content_attributes: buttons.deep_stringify_keys)
  end

  it 'never tells the browser a follow-up before it is sent' do
    reply = exchange('answer_complete')
    reply.update!(additional_attributes: reply.additional_attributes.merge('captain_if_quiet' => { 'text' => 'Summer or winter?' }))

    expect(reply.push_event_data.to_json).not_to include('Summer or winter?')
    expect(reply.push_event_data[:additional_attributes]).to include('captain_reply_final' => true)
  end

  it 'respects opt-out before generation but keeps a required reminder' do
    assistant.update!(config: { 'follow_up_questions' => false })
    expect(service.perform(kind: 'check_in', message_id: exchange('answer_complete').id)).to be_nil
    expect(check_in_writer).not_to have_received(:generated)
    expect(service.perform(kind: 'question', message_id: exchange('awaiting_answer').id)).to be_present
  end

  it 'discards a late grant when the merchant opts out during generation' do
    reply = exchange('answer_complete')
    allow(check_in_writer).to receive(:generated) do
      assistant.update!(config: { 'follow_up_questions' => false })
      { text: 'Need help?' }
    end
    expect(follow_up('check_in', reply)).to be_nil
  end

  it 'does not show a late grant for an edited reply with the same id' do
    reply = exchange('answer_complete')
    allow(check_in_writer).to receive(:generated) do
      reply.update!(content: 'Revised reply', updated_at: 1.second.from_now)
      { text: 'Need help?' }
    end
    expect(follow_up('check_in', reply)).to be_nil
  end

  it 'discards the grant when staff takes over while the writer runs' do
    reply = exchange('answer_complete')
    allow(check_in_writer).to receive(:generated) do
      conversation.update!(status: :open)
      { text: 'Need help?' }
    end
    expect(follow_up('check_in', reply)).to be_nil
  end

  it 'rechecks the inbox assignment even in a cached request' do
    reply = exchange('answer_complete')
    allow(check_in_writer).to receive(:generated) do
      inbox.captain_inbox.destroy!
      { text: 'Need help?' }
    end
    ActiveRecord::Base.cache { expect(follow_up('check_in', reply)).to be_nil }
  end

  it 'does not prompt a visitor who revoked follow-up permission during generation' do
    reply = exchange('answer_complete')
    allow(check_in_writer).to receive(:generated) do
      conversation.messages.incoming.first.update!(content: 'Chat only')
      { text: 'Need help?' }
    end
    expect(follow_up('check_in', reply)).to be_nil
  end

  proposed = %w[Shipping Shipping Refund Warranty Accessories Manuals]
  allowed = %w[Shipping Warranty Accessories]
  [0, 1, 2, 3, 4, 5].each do |cap|
    it "applies the merchant and widget caps for #{cap} choices" do
      assistant.update!(config: { 'suggested_replies' => cap.positive?, 'max_suggested_replies' => [cap, 1].max })
      reply = exchange('answer_complete')
      replies = proposed.map { |name| { 'label' => name, 'message' => "Tell me about #{name}" } }
      allow(check_in_writer).to receive(:generated).and_return(text: 'What else would help?', suggested_replies: replies)
      items = Array(follow_up('check_in', reply).content_attributes['items'])
      expect(items.pluck('title')).to eq(allowed.take(cap))
    end
  end

  # Each claim happens 40 seconds after its reply, well past the cooldowns, so only the caps can refuse it.
  def claim_later(kind, reply, for_conversation = conversation)
    travel_to(reply.created_at + 40.seconds) { follow_up(kind, reply, for_conversation) }
  end

  it 'never grants a second check-in in the conversation, however often the visitor answers' do
    expect(claim_later('check_in', exchange('answer_complete', at: 30.minutes.ago))).to be_present

    [20, 10].each do |minutes|
      service.perform(kind: 'activity')
      expect(claim_later('check_in', exchange('answer_complete', at: minutes.minutes.ago))).to be_nil
    end
  end

  it 'grants no check-in in another conversation during the same visit' do
    claim_later('check_in', exchange('answer_complete', at: 20.minutes.ago))
    other = create(:conversation, account: account, inbox: inbox, contact: conversation.contact, contact_inbox: contact_inbox, status: :pending)

    expect(claim_later('check_in', exchange('answer_complete', at: 10.minutes.ago, in_conversation: other), other)).to be_nil
  end

  it 'claims each reply once, so a reload or second tab gets nothing' do
    reply = exchange('answer_complete')
    service.perform(kind: 'check_in', message_id: reply.id)

    expect(follow_up('check_in', reply)).to be_nil
    expect(WidgetAttentionEvent.where(conversation: conversation).count).to eq(1)
  end

  it 'waits for the configured quiet time' do
    reply = exchange('answer_complete', at: 10.seconds.ago)

    expect(follow_up('check_in', reply)).to be_nil
  end

  it 'grants nothing for a reply that is not the latest message' do
    reply = exchange('answer_complete')
    create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :incoming, sender: conversation.contact)

    expect(follow_up('check_in', reply)).to be_nil
  end

  it 'grants nothing when the reply already offered a next step or its intent is unknown' do
    expect(service.perform(kind: 'check_in', message_id: exchange('offered').id)).to be_nil
    expect(service.perform(kind: 'question', message_id: exchange('none').id)).to be_nil
  end

  it 'gives at most two question cues per visit, three minutes apart' do
    first = exchange('awaiting_answer', at: 10.minutes.ago)
    travel_to(first.created_at + 30.seconds) { expect(service.perform(kind: 'question', message_id: first.id)).to be_present }

    second = exchange('awaiting_answer', at: 8.minutes.ago)
    travel_to(second.created_at + 30.seconds) { expect(service.perform(kind: 'question', message_id: second.id)).to be_nil }

    third = exchange('awaiting_answer', at: 5.minutes.ago)
    travel_to(third.created_at + 30.seconds) { expect(service.perform(kind: 'question', message_id: third.id)).to be_present }

    fourth = exchange('awaiting_answer')
    expect(service.perform(kind: 'question', message_id: fourth.id)).to be_nil
  end

  it 'stops automatic re-engagement after the visitor dismisses it' do
    service.perform(kind: 'snooze')

    expect(service.perform(kind: 'check_in', message_id: exchange('answer_complete').id)).to be_nil
  end

  it 'keeps the conversation cap after a new visit starts' do
    claim_later('check_in', exchange('answer_complete', at: 2.hours.ago))
    service.perform(kind: 'activity')

    expect(WidgetAttentionSession.find_by(contact_inbox: contact_inbox)).not_to be_checked_in
    expect(service.perform(kind: 'check_in', message_id: exchange('answer_complete').id)).to be_nil
  end

  it 'follows up while a colleague is awaited, and stops once one answers' do
    assistant.update!(config: { 'continue_while_waiting' => true })
    conversation.update!(status: :open)
    reply = exchange('answer_complete')
    expect(follow_up('check_in', reply)).to be_present

    other = create(:conversation, account: account, inbox: inbox, contact: conversation.contact, contact_inbox: contact_inbox, status: :open)
    answered = exchange('awaiting_answer', in_conversation: other)
    create(:message, conversation: other, account: account, inbox: inbox, message_type: :outgoing, sender: create(:user, account: account),
                     created_at: 2.minutes.ago)
    WidgetAttentionSession.for(contact_inbox).update!(last_cue_at: nil)
    expect(service(other).perform(kind: 'question', message_id: answered.id)).to be_nil
  end

  it 'grants nothing while a human owns the conversation' do
    reply = exchange('answer_complete')
    conversation.update!(status: :open)

    expect(follow_up('check_in', reply)).to be_nil
  end

  it 'grants one sound per reply and keeps sounds 30 seconds apart' do
    reply = exchange('answer_complete', at: 20.seconds.ago)
    expect(service.perform(kind: 'sound', message_id: reply.id)).to include(kind: 'sound')
    expect(service.perform(kind: 'sound', message_id: reply.id)).to be_nil

    expect(service.perform(kind: 'sound', message_id: exchange('answer_complete', at: Time.current).id)).to be_nil
  end

  it 'records what the visitor did with a claim' do
    grant = service.perform(kind: 'question', message_id: exchange('awaiting_answer').id)

    service.perform(kind: 'presented', event_id: grant[:event_id])
    service.perform(kind: 'dismissed', event_id: grant[:event_id])

    expect(WidgetAttentionEvent.find(grant[:event_id]).status).to eq('dismissed')
  end

  describe 'a follow-up the assistant already wrote' do
    def nudged(intent, wait: 'usual', at: 1.minute.ago, text: 'Is it for two people or a family?')
      exchange(intent, at: at).tap do |reply|
        reply.update!(additional_attributes: reply.additional_attributes.merge('captain_if_quiet' => { 'text' => text, 'wait' => wait }))
      end
    end

    it 'is posted as written, for a waiting question and after a complete answer, without another model call' do
      expect(follow_up('question', nudged('awaiting_answer'))).to have_attributes(content: 'Is it for two people or a family?')
      travel 4.minutes do
        expect(follow_up('check_in', nudged('answer_complete'))).to have_attributes(content: 'Is it for two people or a family?')
      end
      expect(check_in_writer).not_to have_received(:generated)
    end

    it 'takes the open answer buttons and the scenario agent of its question along' do
      reply = nudged('awaiting_answer')
      buttons = [{ 'title' => 'Two', 'value' => 'Two people' }, { 'title' => 'Family', 'value' => 'A family' }]
      reply.update!(content_type: :input_select, content_attributes: { items: buttons },
                    additional_attributes: reply.additional_attributes.merge('agent_name' => 'scenario_7_tents_agent'))
      message = follow_up('question', reply)

      expect(message).to have_attributes(content_type: 'input_select', content_attributes: include('items' => buttons))
      expect(message.additional_attributes).to include('agent_name' => 'scenario_7_tents_agent', 'captain_initiated' => 'widget_follow_up')
      history = Captain::Conversation::MessageHistoryBuilderService.new(conversation: conversation).perform
      expect(history.last).to include(role: 'assistant', content: start_with('Is it for two people or a family?'))
    end

    it 'is never followed by another one' do
      message = follow_up('question', nudged('awaiting_answer'))

      travel(4.minutes) { %w[question check_in].each { |kind| expect(follow_up(kind, message)).to be_nil } }
    end

    it 'waits longer when the visitor needs time' do
      reply = nudged('awaiting_answer', wait: 'longer', at: 45.seconds.ago)
      expect(follow_up('question', reply)).to be_nil
      travel(20.seconds) { expect(follow_up('question', reply)).to be_present }
    end

    it 'is dropped when the rules changed since it was written, and never reaches a chat a person took over' do
      assistant.update!(config: { 'reply_policy' => { 'hide_prices' => true } })
      expect(follow_up('question', nudged('awaiting_answer', text: 'The one for €49?'))).to be_nil

      reply = nudged('awaiting_answer')
      conversation.update!(status: :open)
      expect(follow_up('question', reply)).to be_nil
    end

    it 'stays unsaid after the visitor refused to be contacted' do
      reply = nudged('awaiting_answer')
      conversation.messages.incoming.last.update!(content: 'Please stop')

      expect(follow_up('question', reply)).to be_nil
    end
  end
end
