require 'rails_helper'

RSpec.describe Captain::Evals::ChatRun do
  let(:suite) { Captain::Evals::ChatSuite.load('drone_shop') }
  let(:facts) { instance_double(Captain::Evals::ChatFacts, checks: [fixed_check], to_h: { handoff: false }, to_s: 'Nothing') }
  let(:fixed_check) { { name: 'handoff', pass: true, required: true, detail: '' } }
  let(:grades) { Hash.new { |all, id| all[id] = [] } }
  let(:out_dir) { Dir.mktmpdir }

  before do
    create(:installation_config, name: 'CAPTAIN_OPEN_AI_API_KEY', value: 'test-key')
    allow(Captain::Evals::SimulatedChat).to receive(:install!)
    allow(Captain::Evals::SimulatedChat).to receive(:new) do |test_case:, **|
      chat = { screen: "Customer: #{test_case['id']}", facts: facts, llm_calls: 3,
               router_model: 'router', direct_model: 'direct', action_model: 'action' }
      instance_double(Captain::Evals::SimulatedChat, run: chat)
    end
    allow(Captain::Evals::Grader).to receive(:new) do |chat_case:, **|
      instance_double(Captain::Evals::Grader).tap do |grader|
        allow(grader).to receive(:grade) { [{ name: 'truthful', required: true, detail: 'why' }.merge(pass: grades[chat_case['id']].shift != false)] }
      end
    end
  end

  after { FileUtils.remove_entry(out_dir) }

  def mark_known(reasons)
    reasons.each { |id, reason| suite.cases.find { |chat_case| chat_case['id'] == id }['known_issue'] = reason }
  end

  def run(only: %w[D01 D02 D03], **) = described_class.new(suites: [suite], only: only, repeat: 2, parallel: 1, **)

  it 'allows a release when every important chat passes each time' do
    finished = run.perform

    expect(finished).to have_attributes(passed?: true, blockers: [], pass_rate: 1.0)
    expect(finished.results.pluck(:passed)).to eq([2, 2, 2])
    expect(finished.quality).to eq('truthful' => 1.0)
  end

  it 'blocks a release when an important chat fails once' do
    grades['D02'] = [true, false]
    finished = run(min_pass: 0.5).perform

    expect(finished).not_to be_passed
    expect(finished.blockers).to eq(['D02 An unanswered question is not asked twice (1/2)'])
  end

  it 'blocks a release when too many other chats fail' do
    grades['D01'] = [true, false]

    expect(run(min_pass: 0.5).perform).to be_passed
    grades['D01'] = [true, false]
    expect(run.perform.blockers).to eq(['only 83% of all chats passed, 90% are needed'])
  end

  it 'plays a chat again after a model error and never counts it as passed when the error stays' do
    attempts = 0
    allow(Captain::Evals::SimulatedChat).to receive(:new) do
      instance_double(Captain::Evals::SimulatedChat).tap do |chat|
        allow(chat).to receive(:run) { (attempts += 1) == 1 ? raise(Faraday::TimeoutError, 'slow') : { screen: 'ok', facts: facts } }
      end
    end
    finished = described_class.new(suites: [suite], only: ['D02'], repeat: 1, parallel: 1).perform
    expect(finished).to be_passed
    expect(attempts).to eq(2)
    report = Captain::Evals::ChatReport.new(finished, out_dir: out_dir).markdown
    expect(report).to include("## Tried again after an error\n\n- D02: Faraday::TimeoutError: slow")

    broken = instance_double(Captain::Evals::SimulatedChat, run: { screen: '', error: 'down' })
    allow(Captain::Evals::SimulatedChat).to receive(:new).and_return(broken)
    finished = described_class.new(suites: [suite], only: ['D02'], repeat: 1, parallel: 1).perform
    expect(finished).not_to be_passed
    expect(finished.results.first[:repeats].first).to include(blocked: true, error: 'down')
  end

  it 'grades a finished chat again after a grader error and keeps its failed check' do
    fixed_check[:pass] = false
    tries = 0
    allow(Captain::Evals::Grader).to receive(:new) do
      instance_double(Captain::Evals::Grader).tap do |grader|
        allow(grader).to receive(:grade) {
          (tries += 1) == 1 ? raise(Faraday::TimeoutError, 'slow') : [{ name: 'truthful', required: true, pass: true }]
        }
      end
    end
    finished = described_class.new(suites: [suite], only: ['D02'], repeat: 1, parallel: 1).perform

    expect(Captain::Evals::SimulatedChat).to have_received(:new).once
    expect(finished.results.first[:repeats].first).to include(pass: false, blocked: false, retried: 'Faraday::TimeoutError: slow')
  end

  it 'does not call one suite a release and counts a known issue that is played alone' do
    mark_known('D04' => 'The word list needs an apostrophe.', 'D05' => 'The word list knows representatives.')
    expect(described_class.new(suites: [suite], repeat: 1, parallel: 1).perform.verdict).to eq('SELECTED CHATS OK')

    grades['D04'] = [false, false]
    expect(run(only: ['D04']).perform).to have_attributes(verdict: 'DO NOT RELEASE', pass_rate: 0.0)
  end

  it 'plays and reports a known issue without counting it' do
    mark_known('D04' => 'The word list needs an apostrophe.', 'D05' => 'The word list knows representatives.')
    grades['D04'] = [false, false]
    grades['D05'] = [true, true]
    finished = run(only: %w[D01 D04 D05]).perform

    expect(finished).to have_attributes(passed?: true, pass_rate: 1.0, verdict: 'SELECTED CHATS OK')
    expect(Captain::Evals::ChatReport.new(finished, out_dir: out_dir).markdown)
      .to include('**100%** of 2 (at least 90% needed); 4 more have a known issue',
                  '- D04 A refusal without an apostrophe counts (0/2): The word list', 'a person (**passes now: remove `known_issue`**)')
  end

  it 'ends with the error when a chat cannot be set up, and starts no further chat' do
    started = 0
    allow(Captain::Evals::SimulatedChat).to receive(:new) do
      started += 1
      raise Captain::Evals::Run::SetupError, 'model outside the allowed set'
    end

    expect { Timeout.timeout(5) { run.perform } }.to raise_error(Captain::Evals::Run::SetupError, /allowed set/)
    expect(started).to eq(1)
  end

  it 'sets the production routing for the run and restores the environment' do
    seen = nil
    allow(facts).to receive(:checks) { (seen = ENV.fetch('CAPTAIN_REPLY_SCHEMA_V2', nil)) && [fixed_check] }
    with_modified_env CAPTAIN_REPLY_SCHEMA_V2: 'off' do
      run.perform
      expect(ENV.fetch('CAPTAIN_REPLY_SCHEMA_V2')).to eq('off')
    end
    expect(seen).to eq('on')
  end

  it 'refuses a setup that would fail halfway' do
    expect { run(parallel: 50).check_setup! }.to raise_error(Captain::Evals::Run::SetupError, /database connections/)
    expect { described_class.new(suites: [suite], only: ['ZZ']).check_setup! }.to raise_error(Captain::Evals::Run::SetupError, /Unknown chats: ZZ/)
    with_modified_env CAPTAIN_EVAL_ALLOWED_MODELS: 'other' do
      expect { run.check_setup! }.to raise_error(Captain::Evals::Run::SetupError, /customer/)
    end
  end

  it 'writes a report with the reasons, the failed chat and what got worse than the baseline' do
    good = Captain::Evals::ChatReport.new(run.perform, out_dir: out_dir).write.last
    grades['D02'] = [false, true]
    finished = run(baseline: JSON.parse(File.read(good))).perform
    markdown = Captain::Evals::ChatReport.new(finished, out_dir: out_dir).markdown

    expect(markdown).to include('DO NOT RELEASE', '- D02 An unanswered question is not asked twice (1/2)', '## Worse than the baseline',
                                '**truthful**: why', 'Customer: D02', 'customer `intent-router`', 'router `router`')
    expect(JSON.parse(File.read(good))).to include('passed' => true, 'pass_rate' => 1.0)
  end
end
