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

  it 'knows the wait even when the text is missing' do
    expect(described_class.wait_of({ 'if_quiet' => { 'wait' => 'longer', 'text' => '' } })).to eq('longer')
    expect([nil, 'text', {}, { 'if_quiet' => 'later' }].map { |response| described_class.wait_of(response) }).to all(be_nil)
  end
end
