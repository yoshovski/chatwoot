require 'rails_helper'

RSpec.describe Captain::Conversation::AutomationGuard do
  let(:conversation) { create(:conversation, status: :pending) }
  let(:guard) { described_class.new(conversation) }

  it 'coalesces overlapping workers, releases on failure, and distinguishes operations and turns' do
    other = described_class.new(conversation)
    expect do
      guard.run(1) do
        expect(other.run(1) { raise 'concurrent' }).to eq(:duplicate)
        expect(other.run(2) { raise 'concurrent' }).to eq(:busy)
        raise 'provider failed'
      end
    end.to raise_error('provider failed')
    expect(other.run(1) { :ok }).to eq(:ok)
    expect(guard.run(1) { raise 'duplicate' }).to eq(:duplicate)
    expect(guard.run(1, operation: 'widget') { :ok }).to eq(:ok)
    expect(described_class.current).to be_nil
  end

  it 'does not release another worker’s lease after expiry' do
    guard.run(1) do
      key = guard.send(:lock_key)
      Redis::Alfred.set(key, 'replacement')
      expect(guard.active?).to be(false)
      expect { guard.request { raise 'paid' } }.to raise_error(described_class::LimitReached)
    end
    expect(described_class.new(conversation).run(2) { :ok }).to eq(:busy)
  end

  it 'normalizes punctuation and case without dropping numbers or non-Latin text' do
    with_modified_env CAPTAIN_REPEAT_LIMIT: '3' do
      ['T25 価格?', 't25 価格!', 'T25  価格'].each do |text|
        create(:message, conversation: conversation, sender: conversation.contact, message_type: :incoming, content: text)
      end
      expect(guard).to be_limited
      create(:message, conversation: conversation, sender: conversation.contact, message_type: :incoming, content: 'T50 価格')
      expect(guard).not_to be_limited
      expect(guard.pause!).to be_truthy
      expect(guard.pause!).to be_falsey
      expect(described_class.proactive(conversation, 'widget') { raise 'paid' }).to be_nil
    end
  end

  it 'temporarily pauses after the configured count of completed answers' do
    assistant = create(:captain_assistant, account: conversation.account)
    with_modified_env CAPTAIN_MAX_ANSWERS_10M: '12' do
      12.times do |index|
        expect(guard).not_to be_limited if index == 11
        create(:message, conversation: conversation, sender: assistant, account: conversation.account, inbox: conversation.inbox,
                         message_type: :outgoing, additional_attributes: { 'captain_reply_final' => true })
        # A follow-up to a quiet visitor is no answer of its own.
        create(:message, conversation: conversation, sender: assistant, account: conversation.account, inbox: conversation.inbox,
                         message_type: :outgoing, additional_attributes: { 'captain_reply_final' => true, 'captain_initiated' => 'widget_follow_up' })
      end
      expect(guard).to be_limited
      travel 11.minutes do
        expect(guard).not_to be_limited
      end
    end
  end

  it 'declines a paid call if no conservative amount was configured' do
    with_modified_env CAPTAIN_SPEND_LIMITS: 'on', CAPTAIN_REQUEST_RESERVE_MICRO_USD: nil do
      guard.run(1) do
        expect { guard.request { raise 'paid' } }.to raise_error(described_class::LimitReached)
        expect(guard).to be_exhausted
      end
    end
  end
end
