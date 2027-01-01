require 'rails_helper'

RSpec.describe Captain::ReplyPolicy do
  let(:assistant) do
    create(:captain_assistant, config: { 'follow_up_questions' => false,
                                         'reply_policy' => { 'hide_prices' => true, 'hide_links' => true,
                                                             'transfer_phrases' => ['license dispute'] } })
  end
  let(:policy) { described_class.new(assistant) }

  it 'enforces restrictions after generation, including greetings and optional questions' do
    ['€49', '49 USD', 'https://example.org', 'I booked an appointment.', 'We refunded the charge.', 'I saved your details.'].each do |claim|
      response = { 'welcome' => claim, 'response' => 'Answer', 'suggested_replies' => ['Pay'] }
      expect(policy.enforce!(response, {})).to include('response' => policy.fallback, 'reply_replaced' => true)
      expect(response['suggested_replies']).to be_empty
    end
    expect(policy.enforce!({ 'follow_up' => { 'kind' => 'clarification' } }, {})).to have_key('follow_up')
    expect(policy.enforce!({ 'follow_up' => { 'kind' => 'next_step' } }, {})).not_to have_key('follow_up')
  end

  it 'prioritizes direct requests in multiple languages, without routing stock questions to staff' do
    ['Human please', 'Quiero hablar con una persona', 'Parlare con un operatore', 'Mit einem Menschen sprechen'].each do |request|
      expect(policy.priority_reason(request)).to eq('customer_request')
    end
    expect(policy.priority_reason('A license dispute')).to eq('policy_restriction')
    ['I do not want a human', 'Is the lamp in stock?', '¿Hay lámparas en stock?'].each { |text| expect(policy.priority_reason(text)).to be_nil }
  end

  it 'recognizes a request for a person in French, Portuguese and Dutch' do
    ['Je veux parler à un conseiller', 'Je voudrais une personne', 'Quero falar com um atendente', 'Preciso de um humano',
     'Ik wil met een medewerker praten', 'Kan ik praten met een medewerker?'].each do |request|
      expect(policy.priority_reason(request)).to eq('customer_request'), request
    end
    ['Je ne veux pas parler à une personne', 'Não quero falar com um atendente', 'Ik wil geen medewerker',
     'I need agent pricing', 'I need mens shoes',
     'Une tente pour deux personnes'].each { |text| expect(policy.priority_reason(text)).to be_nil, text }
  end

  it 'blocks invented actions in French, Portuguese and Dutch, but not store rules' do
    ["J'ai remboursé votre commande.", 'Je vous ai déjà remboursé.', 'Votre remboursement a été effectué.', 'Já cancelei o seu pedido.',
     'Seu reembolso foi processado.', 'Ik heb uw bestelling geannuleerd.', 'De terugbetaling is verwerkt.'].each do |claim|
      expect(policy.unsafe?(claim)).to be(true), claim
    end
    ['Nous envoyons les commandes sous 24 heures.', 'Enviamos os pedidos em 24 horas.', 'Wij versturen bestellingen binnen 24 uur.'].each do |rule|
      expect(policy.unsafe?(rule)).to be(false), rule
    end
  end

  it 'excuses a rule only when its condition stands right before the event' do
    rules = ['Once your payment is confirmed, we ship.', 'After the refund is issued it takes 5 days.',
             "Yes.\n\nOnce your payment is confirmed, we ship.", 'Dès que le paiement est confirmé, nous expédions.']
    rules.each { |rule| expect(policy.unsafe?(rule)).to be(false), rule }
  end

  it 'lets a rule about a refund pass when its term follows, and still blocks a claim' do
    rules = ['The refund is sent to your original payment method within 5 working days after the tent arrives.',
             'Your refund is issued once we receive the item.', 'Il rimborso è effettuato entro 5 giorni.',
             'Le remboursement est effectué dès que nous recevons la tente.']
    claims = ['Your refund is processed.', 'Your refund is confirmed and will arrive within 5 days.', 'Your refund was sent within 5 days.',
              'Your refund is confirmed. It arrives within 5 days.', 'Il rimborso è effettuato.']
    rules.each { |rule| expect(policy.unsafe?(rule)).to be(false), rule }
    claims.each { |claim| expect(policy.unsafe?(claim)).to be(true), claim }
  end

  it 'blocks an invented confirmation, also with a condition word near it' do
    ['Your appointment is scheduled for Monday after lunch.', 'Your booking is confirmed until 5 January.',
     'Your refund is processed — let me know if you have any questions', 'Your refund is processed - tell me if it is late',
     'Your appointment is scheduled for Friday at 3 pm unless you tell me otherwise.', 'Ihr Termin ist bestätigt bis Freitag.',
     'Su pedido está confirmado para el martes si le parece bien.', 'Votre commande est annulée.',
     'When I cancelled your order, it was still open.'].each { |claim| expect(policy.unsafe?(claim)).to be(true), claim }
  end

  it 'lets ordinary shop answers pass' do
    ['We hebben deze tent op voorraad. Voor 22:00 besteld, morgen verzonden.', 'Votre commande est envoyée sous 24 heures.',
     'Le remboursement est effectué sur le moyen de paiement initial.', "Once we've sent your parcel, you get a tracking link.",
     "If we've already processed your order, you can't change the address anymore.",
     'Wir haben das Zelt auf Lager. Heute bestellt, morgen gesendet.'].each { |answer| expect(policy.unsafe?(answer)).to be(false), answer }
  end

  it 'blocks a claim that only follows a condition' do
    ['After reviewing your order your refund has been processed.', 'Yes and if you look at your bank your refund was issued today.',
     'I checked before and your refund was processed.', 'I already refunded you.'].each { |claim| expect(policy.unsafe?(claim)).to be(true), claim }
  end

  it 'keeps a paragraph that opens with a condition' do
    text = "Thanks for asking!\n\nOnce your payment is confirmed, we ship within 24 hours."
    response = { 'response' => text, 'response_parts' => [{ 'text' => text, 'citation_indexes' => [] }] }

    expect(policy.enforce!(response, {})['response']).to eq(text)
  end

  it 'rejects malformed or unknown policy fields' do
    expect(described_class.valid?('hide_prices' => 'true')).to be(false)
    expect(described_class.valid?('transfer_phrases' => [''])).to be(false)
    expect(described_class.valid?('unsupported' => true)).to be(false)
  end

  it 'knows a restricted topic also inside a request for a person' do
    text = 'Let me talk to a human about my License  Dispute'
    expect(policy.priority_reason(text)).to eq('customer_request')
    expect(policy).to be_restricted(text)
    expect(policy).not_to be_restricted('Let me talk to a human')
  end

  it 'separates a channel objection from a direct request for a person' do
    ['I do not want email, I want a human', 'No quiero correo, pero quiero hablar con una persona',
     'Non voglio email ma vorrei un operatore', 'Nicht per E-Mail, aber bitte einen Mitarbeiter'].each do |request|
      expect(policy.priority_reason(request)).to eq('customer_request')
    end
    ['No necesito un agente', 'Non voglio parlare con una persona', 'Bitte keinen Mitarbeiter',
     'I want an AI agent', 'I do not want to talk to a human'].each { |text| expect(policy.priority_reason(text)).to be_nil }
  end

  it 'blocks localized stock, passive completion and unreceipted lead claims' do
    assistant.config['reply_policy']['hide_stock'] = true
    ['Only 2 left', 'Sin existencias', 'Sofort lieferbar', 'In magazzino', 'El pago fue confirmado',
     'Ihre Daten gespeichert', 'Il rimborso è stato effettuato', 'E-Mail wurde gesendet', 'Hemos guardado tus datos'].each do |claim|
      expect(policy.unsafe?(claim)).to be(true)
    end
    expect(policy.unsafe?('Ho salvato i tuoi dati', captured: true)).to be(false)
  end

  it 'lets the agent explain a rule but not claim that it was done' do
    ['Once your payment is confirmed, we ship within 24 hours.', 'We ship once payment is completed.',
     'After your refund is processed, the money arrives in 5 to 10 days.', 'Una vez que el pago fue confirmado, enviamos el pedido.',
     'Sobald Ihre Zahlung bestätigt wurde, versenden wir.'].each do |rule|
      expect(described_class.new(create(:captain_assistant)).unsafe?(rule)).to be(false), rule
    end
    ['Your payment was confirmed.', 'After checking, your refund was processed.', 'I have refunded your order.',
     'Once it arrives, tell us. Your refund was processed.', 'Su reembolso fue procesado.'].each do |claim|
      expect(described_class.new(create(:captain_assistant)).unsafe?(claim)).to be(true), claim
    end
  end

  it 'reads each reply part on its own, so a rule in one part does not excuse a claim in the next' do
    parts = [{ 'text' => 'We ship when it is ready' }, { 'text' => 'Your refund was processed.' }]
    expect(described_class.new(create(:captain_assistant)).unsafe?(parts.to_json)).to be(true)
  end
end
