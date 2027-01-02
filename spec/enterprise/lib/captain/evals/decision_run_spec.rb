require 'rails_helper'

RSpec.describe Captain::Evals::DecisionRun do
  let(:model) { instance_double(Captain::Assistant::DecisionModel) }

  before { allow(Captain::Assistant::DecisionModel).to receive_messages(new: model, on?: true) }

  it 'has both answers for every question of production' do
    questions = [*Captain::Conversation::VisitorMeaning::QUESTIONS.keys.map(&:to_s), 'quiet_rule',
                 Captain::Reply::ClaimCheck::KEY, Captain::Conversation::HandoffCheck::ID]
    by_question = described_class.examples.group_by(&:question)

    expect(by_question.keys).to match_array(questions)
    expect(by_question.values.map { |examples| examples.map(&:expected).uniq }).to all(contain_exactly(true, false))
  end

  it 'counts right answers, missed ones and false alarms' do
    examples = described_class.examples.select { |example| example.question == 'person' && example.language == 'en' }
    allow(model).to receive(:decide) { |_stage, questions, _state| questions.transform_values { true } }
    run = described_class.new(examples: examples).perform

    wrong = examples.count { |example| !example.expected }
    expect(run.summary.first).to eq("person: #{examples.size - wrong}/#{examples.size} right, 0 missed, #{wrong} false alarms, 0 without an answer")
    expect(run.mistakes.size).to eq(wrong)
  end
end
