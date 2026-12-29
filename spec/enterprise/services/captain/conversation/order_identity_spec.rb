require 'rails_helper'

RSpec.describe Captain::Conversation::OrderIdentity do
  let(:conversation) { create(:conversation) }
  let(:contact) { conversation.contact }
  let(:message) do
    create(:message, conversation: conversation, account: conversation.account, inbox: conversation.inbox, sender: contact, message_type: :incoming,
                     content: 'Track #1250 for visitor@example.org')
  end

  def identity(turn, chat: conversation, account_id: conversation.account_id)
    described_class.new(account_id: account_id, conversation_id: chat.id, message_id: turn.id)
  end

  before { contact.update!(email: 'visitor@example.org') }

  it 'accepts only the pair from the visitor and refuses stale or conflicting identities' do
    expect(identity(message).matches?('1250', 'Visitor@example.org')).to be(true)
    expect(identity(message).matches?('125', 'visitor@example.org')).to be(false)
    expect(identity(message).matches?('1250', 'invented@example.org')).to be(false)
    contact.update!(email: 'other@example.org')
    expect(identity(message).supplied?).to be(false)
    contact.update!(email: 'visitor@example.org')
    create(:message, conversation: conversation, account: conversation.account, inbox: conversation.inbox, sender: contact, message_type: :incoming,
                     content: 'Wait')
    expect(identity(message).supplied?).to be(false)
  end

  it 'allows a two-turn clarification and expires it' do
    message.update!(content: 'Pedido #1250')
    followup = create(:message, conversation: conversation, account: conversation.account, inbox: conversation.inbox, sender: contact,
                                message_type: :incoming, content: 'visitor@example.org')
    expect(identity(followup).supplied?).to be(true)
    travel 11.minutes do
      expect(identity(followup).supplied?).to be(false)
    end
  end

  it 'does not use a foreign conversation or a number embedded in an identifier' do
    expect(identity(message, chat: create(:conversation)).supplied?).to be(false)
    message.update!(content: 'Model T1250 visitor@example.org')
    expect(identity(message).supplied?).to be(false)
  end

  it 'respects an exact store name and never treats a partial order number as a match' do
    message.update!(content: 'Pedido #SHOP1250-EU visitor@example.org')
    expect(identity(message).matches?('SHOP1250-EU', 'visitor@example.org')).to be(true)
    expect(identity(message).matches?('1250', 'visitor@example.org')).to be(false)
    expect(identity(message, account_id: create(:account).id).supplied?).to be(false)
    message.update!(content: 'Order #1250-2 visitor@example.org')
    expect(identity(message).supplied?).to be(false)
  end

  it 'matches the single number in a store-decorated receipt and rejects any conflicting prefix or additional number' do
    %w[#SHOP1250 #1250-EU #1250 1250].each { |name| expect(described_class.store_match?('1250', name)).to be(true) }
    %w[#125 #01250 #1250-EU-2 #1250-2 #1250/2].each { |name| expect(described_class.store_match?('1250', name)).to be(false) }
    expect(described_class.store_match?('SHOP1250', '#OTHER1250')).to be(false)
    expect(described_class.store_match?('SHOP1250', '#SHOP1250')).to be(true)
  end
end
