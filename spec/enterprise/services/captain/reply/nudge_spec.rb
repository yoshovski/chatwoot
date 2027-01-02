require 'rails_helper'

RSpec.describe Captain::Reply::Nudge do
  it 'turns the wait the assistant picked into seconds, also around another usual wait' do
    seconds = ->(usual) { ['shorter', 'usual', 'longer', nil, 'soon'].map { |wait| described_class.delay_seconds(usual, wait) } }

    expect(seconds.call(30)).to eq([20, 30, 90, 30, 30])
    expect(seconds.call(35)).to eq([23, 35, 105, 35, 35])
    # Never shorter than 20 seconds unless the usual wait is, never past the life of a reply unless the usual wait is.
    expect(seconds.call(10)).to eq([10, 10, 90, 10, 10])
    expect(seconds.call(120)).to eq([80, 120, 240, 120, 120])
    expect(seconds.call(300)).to eq([200, 300, 300, 300, 300])
  end

  it 'keeps the decision and the wait of a reply that changed' do
    output = { 'if_quiet' => { 'stay_silent' => true, 'wait' => 'longer', 'text' => 'Is it for two people?' } }
    described_class.drop_text!(output)
    expect(output).to eq('if_quiet' => { 'stay_silent' => true, 'wait' => 'longer' })
    expect { described_class.drop_text!({}) }.not_to raise_error
  end

  it 'never repeats the reply as its follow-up' do
    nudge = lambda do |text|
      response = { 'response' => 'The lamp costs 49 dollars.', 'if_quiet' => { 'stay_silent' => false, 'text' => text, 'wait' => 'usual' } }
      described_class.from_response(response, create(:captain_assistant))
    end

    expect(nudge.call('The lamp costs 49 dollars.')).to be_nil
    expect(nudge.call('Shall I show you a smaller one?')).to include('text' => 'Shall I show you a smaller one?')
  end

  it 'knows the wait even when the text is missing' do
    expect(described_class.wait_of({ 'if_quiet' => { 'wait' => 'longer', 'text' => '' } })).to eq('longer')
    expect([nil, 'text', {}, { 'if_quiet' => 'later' }].map { |response| described_class.wait_of(response) }).to all(be_nil)
  end
end
