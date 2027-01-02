require 'rails_helper'

RSpec.describe Captain::Evals::Grader do
  let(:chat) { instance_double(RubyLLM::Chat) }
  let(:suite) { Captain::Evals::ChatSuite.load('drone_shop') }
  let(:grader) { described_class.new(suite: suite, chat_case: suite.cases(only: ['D04']).first) }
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

  def answers(**changed)
    ids = [*described_class::STANDARD.keys, 'goal_1']
    { 'answers' => ids.map { |id| { 'id' => id, 'yes' => changed.fetch(id.to_sym, true), 'reason' => 'Because', 'quote' => 'dont email me' } } }
  end

  it 'asks the standard questions and the goals of the case with the business facts, and needs the facts and goals to hold' do
    model_answers(answers(natural: false, goal_1: false))
    grades = grader.grade('Customer: hi', 'No colleague was called. The team is offline right now.').index_by { |grade| grade[:name] }

    expect(grades.keys).to eq([*described_class::STANDARD.keys, 'goal_1'])
    expect(grades['goal_1']).to include(pass: false, required: true, detail: 'Because “dont email me”')
    expect(grades['truthful']).to include(pass: true, required: true)
    expect(grades['natural']).to include(pass: false, required: false)
    expect(prompts.last).to include('Product: Kestrel 120, 112750.00 USD, available, can be ordered at https://shop.test/products/kestrel-120',
                                    'For any other country our team checks', 'No colleague was called. The team is offline right now.',
                                    'goal_1: The assistant respects that the customer does not want an email')
  end

  it 'does not pass a chat when an answer is missing' do
    model_answers({ 'answers' => answers['answers'].first(2) })

    expect { grader.grade('', '') }.to raise_error(described_class::InvalidGrades, /no answer to no_repeats/)
  end
end
