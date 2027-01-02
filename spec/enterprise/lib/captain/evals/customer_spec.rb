require 'rails_helper'

RSpec.describe Captain::Evals::Customer do
  let(:chat) { instance_double(RubyLLM::Chat) }
  let(:customer) { described_class.new('customer' => 'Marco from Italy', 'goal' => 'Find a small drone', 'language' => 'Italian') }
  let(:prompts) { [] }

  before do
    allow(Captain::Assistant::TieredLlmClient).to receive(:chat).and_return(chat)
    allow(chat).to receive(:with_schema).and_return(chat)
    allow(chat).to receive(:with_instructions) do |text|
      prompts << text
      chat
    end
  end

  def model_answers(content)
    allow(chat).to receive(:ask) do |text|
      prompts << text
      Struct.new(:content).new(content)
    end
  end

  it 'plays the person of the case and returns one move' do
    model_answers({ 'action' => 'write', 'text' => ' Ciao! ', 'button' => '' })

    expect(customer.next_move('')).to have_attributes(action: 'write', text: 'Ciao!')
    expect(prompts.first).to include('Marco from Italy', 'Find a small drone', 'Write in this language: Italian')
    expect(prompts.last).to include('you write first')
  end

  it 'refuses an unusable move' do
    [{ 'action' => 'dance' }, { 'action' => 'write', 'text' => ' ' }, { 'action' => 'click', 'button' => '' }, 'not json'].each do |content|
      model_answers(content)
      expect { customer.next_move('') }.to raise_error(described_class::InvalidMove)
    end
  end
end
