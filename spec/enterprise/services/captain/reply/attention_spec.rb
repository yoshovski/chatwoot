require 'rails_helper'

RSpec.describe Captain::Reply::Attention do
  let(:assistant) { create(:captain_assistant) }

  def intent(payloads, response: {}, suppressed: false)
    described_class.stamp(payloads, response: response, assistant: assistant, suppressed: suppressed)
                   .map { |payload| payload[:additional_attributes]['captain_attention_intent'] }.uniq.sole
  end

  def text(content, kinds = ['answer']) = { content: content, additional_attributes: { 'captain_segment_kinds' => kinds } }

  it 'marks a complete answer, even when optional buttons follow it' do
    buttons = { content: '', content_type: 'input_select', content_attributes: { 'items' => [{ 'title' => 'Batteries' }] } }

    expect(intent([text('The warranty is 12 months.'), buttons])).to eq('answer_complete')
  end

  it 'marks a reply that asks a clarifying question as waiting for an answer' do
    expect(intent([text('Which drone do you have?', ['question'])])).to eq('awaiting_answer')
    expect(intent([text('It depends.')], response: { 'follow_up' => { 'kind' => 'clarification' } })).to eq('awaiting_answer')
  end

  it 'treats an offered next step as already offering more help' do
    expect(intent([text('Done.')], response: { 'follow_up' => { 'kind' => 'next_step' } })).to eq('offered')
  end

  it 'lets a contact form left empty be followed like a complete answer, unless the merchant wants no follow-ups' do
    expect(described_class.after_contact_form(assistant)).to eq(
      'captain_attention_intent' => 'answer_complete', 'captain_reply_final' => true,
      'captain_attention_delays' => { 'question' => 30_000, 'check_in' => 35_000 }
    )
    assistant.update!(config: { 'follow_up_questions' => false })
    expect(described_class.after_contact_form(assistant)).to include('captain_attention_intent' => 'none')
  end

  it 'stays quiet for forms, handoffs and unclassified questions' do
    expect(intent([{ content: 'Your email', content_type: 'form' }])).to eq('none')
    expect(intent([text('The warranty is 12 months.')], suppressed: true)).to eq('none')
    expect(intent([text('Did that help?')])).to eq('none')
  end

  it 'does not count a question in another script as a finished answer' do
    ['您想要哪种颜色？', 'ما هو مقاسك؟'].each { |question| expect(intent([text(question)])).to eq('none') }
  end

  it 'marks only the last bubble as the end of the reply' do
    stamped = described_class.stamp([text('One.'), text('Two.')], response: {}, assistant: assistant)

    expect(stamped.map { |payload| payload[:additional_attributes]['captain_reply_final'] }).to eq([false, true])
  end

  describe 'the follow-up the assistant wrote with the reply' do
    let(:nudge) { { 'text' => 'Is it for two people, a family or a group?', 'wait' => 'usual' } }
    let(:goodbye) { nudge.merge('stay_silent' => true) }
    let(:offer) { { 'follow_up' => { 'kind' => 'next_step' } } }

    def last_attributes(if_quiet, suppressed: false)
      described_class.stamp([text('One.'), text('The warranty is 12 months.')], response: { 'if_quiet' => if_quiet }, assistant: assistant,
                                                                                suppressed: suppressed).last[:additional_attributes]
    end

    it 'travels on the last bubble only, and the widget learns that there is one' do
      first, last = described_class.stamp([text('One.'), text('Two.')], response: { 'if_quiet' => nudge }, assistant: assistant)
                                   .pluck(:additional_attributes)

      expect(last).to include('captain_if_quiet' => nudge, 'captain_nudge_ready' => true, 'captain_attention_intent' => 'answer_complete')
      expect(first).not_to include('captain_if_quiet', 'captain_nudge_ready')
      expect(Message::WIDGET_ADDITIONAL_ATTRIBUTES).to include('captain_nudge_ready')
      expect(Message::WIDGET_ADDITIONAL_ATTRIBUTES).not_to include('captain_if_quiet')
    end

    it 'asks an offered next step again, and respects a decision to stay silent' do
      expect(intent([text('Done.')], response: offer.merge('if_quiet' => nudge))).to eq('awaiting_answer')
      expect(intent([text('Done.')], response: offer.merge('if_quiet' => goodbye))).to eq('offered')
      expect(intent([text('Glad to help. Bye!')], response: { 'if_quiet' => goodbye })).to eq('none')
      expect(last_attributes(goodbye)).not_to have_key('captain_if_quiet')
    end

    it 'keeps an unanswered question open, also when silence is right' do
      question = text('Which order is it?', ['question'])

      expect(intent([question], response: { 'if_quiet' => goodbye })).to eq('awaiting_answer')
    end

    it 'still follows a complete answer when it wrote nothing usable' do
      [nil, {}, nudge.merge('text' => ' '), nudge.merge('text' => 'See https://shop.example/tents?')].each do |unusable|
        expect(last_attributes(unusable)).to include('captain_attention_intent' => 'answer_complete')
        expect(last_attributes(unusable)).not_to have_key('captain_if_quiet')
      end
    end

    it 'waits as long as the assistant decided for this reply, also when its text is not usable' do
      delays = ->(changes) { last_attributes(nudge.merge(changes))['captain_attention_delays'] }

      expect(delays.call({})).to eq('question' => 30_000, 'check_in' => 35_000)
      expect(delays.call('wait' => 'shorter')).to eq('question' => 20_000, 'check_in' => 23_000)
      expect(delays.call('wait' => 'longer')).to eq('question' => 90_000, 'check_in' => 105_000)
      expect(delays.call('wait' => 'longer', 'text' => ' ')).to eq('question' => 90_000, 'check_in' => 105_000)
    end

    it 'leaves an unanswered question alone too when the follow-ups are off' do
      assistant.update!(config: { 'follow_up_questions' => false })
      expect(intent([text('Which drone do you have?', ['question'])])).to eq('none')
    end

    it 'never carries one on a handoff, a form, an opt-out or an unsafe text' do
      expect(last_attributes(nudge, suppressed: true)).not_to have_key('captain_if_quiet')
      expect(intent([{ content: 'Your email', content_type: 'form' }], response: { 'if_quiet' => nudge })).to eq('none')
      expect(last_attributes(nudge.merge('text' => 'I refunded your order.'))).not_to have_key('captain_if_quiet')

      assistant.update!(config: { 'follow_up_questions' => false })
      expect(last_attributes(nudge)).not_to have_key('captain_if_quiet')
      expect(intent([text('Done.')], response: offer.merge('if_quiet' => nudge))).to eq('offered')
    end
  end
end
