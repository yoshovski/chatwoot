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

  it 'follows the decision about a message in any language, in both directions, but never ignores a plain opt-out' do
    decided = ->(refusal) { { additional_attributes: { 'captain_meaning' => { 'refusal' => refusal } } } }

    say('no thanks thats all', **decided.call(false))
    expect(permission).not_to be_declined
    say('моля, не ми пишете на имейла', **decided.call(true))
    say('and how big is it?', **decided.call(false))
    expect(permission).to be_declined

    conversation.messages.destroy_all
    say('STOP', **decided.call(false))
    expect(permission).to be_declined
  end

  describe 'a yes to our own email offer' do
    let(:assistant) { create(:captain_assistant, account: conversation.account) }

    def ask(text)
      create(:message, conversation: conversation, account: conversation.account, message_type: :outgoing, sender: assistant, content: text)
    end

    it 'permits email in the languages of our visitors' do
      { 'Growth fits well. Shall our team email you an offer for 50,000 subscribers?' => 'Yes, please!',
        '¿Quieres que te enviemos la oferta por correo?' => 'sí, gracias',
        'Sollen wir Ihnen das Angebot per E-Mail schicken?' => 'Ja, gerne.',
        'Souhaitez-vous recevoir une offre par e-mail ?' => "D'accord",
        'Zullen we je een offerte per e-mail sturen?' => 'graag',
        'May our team email you the quote at ann@example.com?' => 'Yes, please do',
        'Is it OK if our team emails you the quote?' => 'Yes, email me the quote',
        'Would you like the quote for 50 seats by email?' => 'Of course',
        'Possiamo inviarle il preventivo via email?' => 'Certo, grazie',
        'Podemos enviar o orçamento por e-mail?' => 'Sim, por favor',
        'Mogen we je mailen over de offerte?' => 'Ja, graag',
        'Wil je dat we je de offerte per e-mail sturen?' => 'Ja' }.each do |offer, answer|
        ask(offer)
        say(answer)
        expect(described_class.new(conversation)).to be_email_permitted, answer
      end
    end

    it 'takes a yes to anything else as an answer to that question' do
      ['Do you camp in summer?', 'Is that the right email address?', 'Can you tell me your email?',
       'I can email you an offer. Do you camp in summer?', 'Is ann@example.com the email we can use?',
       'Can you see the confirmation email in your spam folder?', 'Would you like to connect an email inbox first?',
       'Would you like the plan with email support?', 'Would you like to send us an email?', 'Did we email you the invoice?',
       'Shall we email you the quote, or do you want it here?', '¿Quieres enviarnos un correo?', 'Vuoi collegare una casella email?',
       'Souhaitez-vous configurer une boîte mail ?', 'Können wir Ihnen bei der E-Mail-Einrichtung helfen?',
       'Kun je de e-mail in je spam zien?'].each do |question|
        ask(question)
        say('Yes')
        expect(described_class.new(conversation).decision).to eq(:unknown), question
      end
    end

    it 'needs a clear yes, and a later refusal wins' do
      ask('Shall our team email you an offer?')
      say('yes but how much is it')
      expect(described_class.new(conversation).decision).to eq(:unknown)

      ask('Shall our team email you an offer?')
      say('Yes')
      say('No emails please')
      expect(described_class.new(conversation)).to be_declined
    end

    it 'takes a plain no as a refusal only when it answers the offer' do
      ask('Möchten Sie auch den Schlafsack sehen?')
      say('Nein danke')
      expect(described_class.new(conversation).decision).to eq(:unknown)

      ask('Sollen wir Ihnen das Angebot per E-Mail schicken?')
      say('Nein danke')
      expect(described_class.new(conversation)).to be_declined
    end

    it 'keeps the offer open after a follow-up that asks nothing' do
      ask('Shall our team email you an offer?')
      follow_up = ask('It lists the yearly price too.')
      follow_up.update!(additional_attributes: { 'captain_initiated' => 'widget_follow_up' })
      say('Yes')
      expect(described_class.new(conversation)).to be_email_permitted

      ask('Shall our team email you an offer?')
      ask('Do you camp in summer?').update!(additional_attributes: { 'captain_initiated' => 'widget_follow_up' })
      say('Yes')
      expect(permission.send(:offered_before?, conversation.messages.maximum(:id))).to be(false)
    end

    it 'takes a yes to "still there?" for just that' do
      ask('Shall our team email you an offer?')
      ask('Still there? If you are not sure what the offer covers, I can list it here.')
        .update!(additional_attributes: { 'captain_initiated' => 'widget_follow_up' })
      say('Yes')
      expect(described_class.new(conversation).decision).to eq(:unknown)
    end

    it 'still hears a no to the offer after "still there?"' do
      ['No', 'Nein danke', 'No, gracias'].each do |answer|
        say('Please email me')
        ask('Shall our team email you an offer?')
        ask('Still there? I can also list the offer here.').update!(additional_attributes: { 'captain_initiated' => 'widget_follow_up' })
        say(answer)
        expect(described_class.new(conversation)).to be_declined, answer
      end
    end

    def follow_up_with(text, **)
      ask(text).tap { |message| message.update!(additional_attributes: { 'captain_initiated' => 'widget_follow_up' }, **) }
    end

    def answered(text, intent = 'answer_complete')
      ask(text).tap { |message| message.update!(additional_attributes: { 'captain_attention_intent' => intent }) }
    end

    # The visitor allowed email before, so a refusal that is not heard would let one go out.
    def decision_after(answer, check_in: 'Is there anything else I can help you with?', reply: 'The tent weighs 2 kg.', intent: 'answer_complete')
      say('Please email me')
      answered(reply, intent)
      follow_up_with(check_in)
      say(answer)
      described_class.new(conversation).decision
    end

    it 'hears a no to an offer that the follow-up itself makes' do
      ['No', 'Nein danke'].each do |answer|
        say('Please email me')
        ask('The tent weighs 2 kg.')
        ask('Shall our team email you a quote for the tent?').update!(additional_attributes: { 'captain_initiated' => 'widget_follow_up' })
        say(answer)
        expect(described_class.new(conversation)).to be_declined, answer
      end
    end

    it 'takes "no thanks" to our "anything else?" as the end of the help, not of the contact' do
      ['No thanks', 'no thank you!', "No thanks, that's all", 'No thanks, I’m good. Bye!', 'No thank you, have a nice day'].each do |answer|
        expect(decision_after(answer)).to eq(:email), answer
      end
      expect(decision_after('No thanks', reply: 'Please share your contact details so our team can follow up.')).to eq(:email)
    end

    it 'takes "no thanks" after a thanks the same way, unless the reply offered to get in touch' do
      thanked = lambda do |*bubbles|
        say('Please email me')
        say('great thanks')
        bubbles.each { |text| ask(text).update!(additional_attributes: { 'captain_reply_id' => bubbles.join }) }
        say('No thanks')
        described_class.new(conversation).decision
      end
      expect(thanked.call("You're welcome! Is there anything else I can help you with?")).to eq(:email)
      expect(thanked.call("You're welcome!", 'Is there anything else I can help you with?')).to eq(:email)
      expect(thanked.call('Our team can email you the quote.', 'Is there anything else I can help you with?')).to eq(:declined)
      expect(thanked.call("You're welcome! Anything else is one message away.")).to eq(:declined)
    end

    it 'takes "no thanks" to the check-in half an hour later as a refusal, because an offer may still be open' do
      say('Please email me')
      ask('Shall our team email you an offer?')
      ask('Is there anything else I can help you with?').update!(additional_attributes: { 'captain_initiated' => 'check_in' })
      say('No thanks')
      expect(described_class.new(conversation)).to be_declined
    end

    it 'hears every refusal that starts with the same words' do
      ['please stop', 'stop.', "I don't want to be contacted", "don't text me", 'no phone calls', "I don't want any calls", 'no WhatsApp',
       'no messages', 'no need to contact me', 'leave me alone', 'I do not want to leave my details', 'just the chat please',
       'and no emails please', 'chat only'].each do |rest|
        expect(decision_after("No thanks, #{rest}")).to eq(:declined), rest
      end
    end

    it 'takes "no thanks" as a refusal when we may have offered to get in touch' do
      ['Is a call or WhatsApp easier for you?', 'Shall a colleague look into it?', 'Is email all right for the quote?',
       'Would you like to leave your phone number?', 'Would you like a callback about the quote?', '¿Quieres que te llamemos?',
       'Would you like our sales department to get back to you with a quote?', 'Would you like a reminder when it is back?',
       'Anything else, or shall we call you?', 'Can our team send you anything else?'].each do |check_in|
        expect(decision_after('No thanks', check_in: check_in)).to eq(:declined), check_in
      end
      expect(decision_after('No thanks', check_in: 'Is it for two people or a family?', intent: 'awaiting_answer')).to eq(:declined)

      say('Please email me')
      ask('The tent weighs 2 kg.')
      say('No thanks')
      expect(described_class.new(conversation)).to be_declined
    end

    it 'hears a clicked "no thanks" below an offer, also when a check-in stood before the offer' do
      answered('The tent weighs 2 kg.')
      follow_up_with('Is there anything else I can help you with?')
      no = { title: "No thanks, that's all", value: "No thanks, that's all" }
      ask('Shall our team email you an offer?').update!(content_type: :input_select, content_attributes: { items: [no], submitted_values: [no] })

      expect(described_class.new(conversation)).to be_declined
    end

    it 'reads a button that moved to a follow-up as the answer to the offer it came from' do
      yes = { title: 'Yes, email me the offer', value: 'Yes, email me the offer' }
      buttons = { content_type: :input_select, content_attributes: { items: [yes], submitted_values: [yes] } }
      ask('Do you camp in summer?')
      follow_up_with('Is it more for summer, or for winter?', **buttons)
      expect(described_class.new(conversation).decision).to eq(:unknown)

      ask('Shall our team email you an offer?')
      follow_up_with('Would the offer by email help, or do you prefer it here?', **buttons)
      expect(described_class.new(conversation)).to be_email_permitted
    end

    it 'reads a clicked button as the answer to the offer it stands under' do
      click = lambda do |question, title|
        message = ask(question)
        message.update!(content_type: :input_select, content_attributes: { items: [{ title: title, value: title }],
                                                                           submitted_values: [{ title: title, value: title }] })
        described_class.new(conversation).decision
      end

      expect(click.call('Do you camp in summer?', 'Yes, in summer')).to eq(:unknown)
      expect(click.call('Shall our team email you an offer?', 'Show it here first')).to eq(:unknown)
      expect(click.call('Shall our team email you an offer?', 'Yes, email me the offer')).to eq(:email)
      expect(click.call('Shall our team email you an offer?', 'No thanks')).to eq(:declined)
    end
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

  it 'honors French, Portuguese and Dutch refusals, but not a report about a missing email' do
    ["Ne m'écrivez pas", "Pas d'e-mails", 'Não me envie mensagens', 'Só aqui', 'Geen e-mails', 'Niet bellen',
     'Finalement, ne me contactez pas', 'pas de mail', 'Doch lieber keine Mail', 'Toch maar geen mail', 'Neem geen contact met me op',
     'Afinal não quero e-mails'].each do |text|
      say('Please email me')
      say(text)
      expect(permission).to be_declined, text
    end
    ['Ich habe keine E-Mail bekommen', "Je n'ai pas d'e-mail reçu", 'Ik heb geen e-mail ontvangen', 'Ik heb nog geen e-mail gehad',
     'Vocês não me enviaram o e-mail de confirmação', 'Werkt de garantie alleen hier in Nederland?',
     'Livrez-vous uniquement ici en France ?'].each do |text|
      say('Please email me')
      say(text)
      expect(permission).to be_email_permitted, text
    end
  end

  it 'does not take a declined product or a missing email for a refusal to be contacted' do
    ['No thanks, not that color. Do you have it in blue?', 'I got no email confirmation', 'There is no email from you yet',
     'No phone case, just the charger'].each do |text|
      say(text)
      expect(permission.decision).to eq(:unknown), text
    end
    ['No thanks', 'No emails please', 'no contact', 'No emails from you please', 'I would rather have no calls', 'No contactarme por favor',
     'No thanks, I do not want to leave my email. How much is it?',
     'No thank you, not the email after all. Can you tell me the price here?'].each do |text|
      say('Please email me')
      say(text)
      expect(permission).to be_declined, text
    end
  end
end
