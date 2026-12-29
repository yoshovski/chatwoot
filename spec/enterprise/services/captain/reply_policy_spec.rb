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
      expect(policy.enforce!(response, {})['response']).to eq(policy.fallback)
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

  it 'rejects malformed or unknown policy fields' do
    expect(described_class.valid?('hide_prices' => 'true')).to be(false)
    expect(described_class.valid?('transfer_phrases' => [''])).to be(false)
    expect(described_class.valid?('unsupported' => true)).to be(false)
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
end
