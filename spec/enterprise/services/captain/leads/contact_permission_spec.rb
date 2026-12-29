require 'rails_helper'

RSpec.describe Captain::Leads::ContactPermission do
  let(:conversation) { create(:conversation) }
  let(:permission) { described_class.new(conversation) }

  def say(text, **)
    create(:message, conversation: conversation, account: conversation.account, inbox: conversation.inbox, sender: conversation.contact,
                     message_type: :incoming, content: text, **)
  end

  it 'does not infer permission from other channels, a lead, a question, forwarded text or a staff note' do
    ['I want a demo', 'Human please', 'Why did you email me?', 'Visitor: email me'].each { |text| say(text) }
    say('Email me', private: true)
    expect(permission.decision).to eq(:unknown)
  end

  it 'retains a refusal across interruptions and expires a later direct request' do
    say('Chat only')
    say('Actually I need a demo.')
    expect(permission).to be_declined
    say('Please email me!')
    expect(permission).to be_email_permitted
    travel 25.hours do
      expect(permission).not_to be_email_permitted
    end
  end

  it 'still honors a refusal older than the first page of visitor messages' do
    say('Chat only')
    51.times { say('A question about the product') }
    expect(permission).to be_declined
  end

  it 'honors multilingual refusals' do
    ['Please do not email me', 'No me contactes', 'Non scrivermi', 'Keine E-Mails', 'Stop!', 'No further emails',
     'No más mensajes', 'Non chiamarmi', 'Nicht mehr schreiben'].each do |text|
      say('Please email me')
      say(text)
      expect(permission).to be_declined
    end
  end
end
