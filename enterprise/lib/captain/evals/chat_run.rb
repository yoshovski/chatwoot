# Lets every selected customer chat with the assistant REPEAT times, several chats side by side, and decides whether the result
# is good enough to release. A chat passes when its fixed checks, its own goals and the facts hold; style counts as quality.
class Captain::Evals::ChatRun
  # As in production. Set once for the whole run, because the chats share the environment.
  ENVIRONMENT = { 'CAPTAIN_INTENT_ROUTING_MODE' => 'on', 'CAPTAIN_INTENT_ROUTING_ACCOUNT_IDS' => nil,
                  'CAPTAIN_REPLY_SCHEMA_V2' => 'on', 'CAPTAIN_REPLY_SCHEMA_V2_ACCOUNT_IDS' => nil }.freeze
  # One per move for the customer and about three for the assistant, and the grader at the end.
  CALLS_PER_MOVE = 4
  AVERAGE_MOVES = 7
  # A chat, its background searches and the run itself each hold a database connection.
  CONNECTIONS_PER_CHAT = 3
  MIN_PASS = 0.9
  MAX_PARALLEL = 6
  DEFAULTS = { repeat: 2, parallel: nil, min_pass: MIN_PASS, baseline: nil }.freeze

  class ChatError < StandardError; end

  attr_reader :suites, :repeat, :parallel, :results, :started_at, :min_pass, :baseline

  # The command's variables, see README.md.
  def self.from_env
    list = ->(name) { ENV.fetch(name, '').split(',').map(&:strip).presence }
    baseline = ENV.fetch('BASELINE', '')
    suites = (list.call('SUITE') || Captain::Evals::ChatSuite.names).map { |name| Captain::Evals::ChatSuite.load(name) }
    new(suites: suites, only: list.call('ONLY'), repeat: Integer(ENV.fetch('REPEAT', '2')), parallel: ENV['PARALLEL'].presence&.to_i,
        min_pass: Float(ENV.fetch('MIN_PASS', MIN_PASS.to_s)), baseline: (JSON.parse(File.read(baseline)) if baseline.present?))
  end

  def initialize(suites:, only: nil, **options)
    @suites = suites
    @repeat, @parallel, @min_pass, @baseline = DEFAULTS.merge(options).values_at(:repeat, :parallel, :min_pass, :baseline)
    @parallel ||= [(connections - 1) / CONNECTIONS_PER_CHAT, 1].max.clamp(1, MAX_PARALLEL)
    @only = only
    @selected = suites.flat_map { |suite| suite.cases(only: only).map { |chat_case| [suite, chat_case] } }
    @results = []
  end

  def chats = @selected.size * repeat

  def estimated_calls
    moves = @selected.sum { |_suite, chat_case| chat_case['goal'] ? AVERAGE_MOVES : chat_case['moves'].size }
    repeat * ((moves * CALLS_PER_MOVE) + @selected.size)
  end

  def check_setup!
    unknown = Array(@only) - @selected.map { |_suite, chat_case| chat_case['id'] }
    raise setup_error("Unknown chats: #{unknown.join(', ')}") if unknown.any?
    raise setup_error('CAPTAIN_OPEN_AI_API_KEY is not configured') if InstallationConfig.find_by(name: 'CAPTAIN_OPEN_AI_API_KEY')&.value.blank?

    { customer: Captain::Evals::Customer.model, grader: Captain::Evals::Grader.model }.each do |role, model|
      Captain::Evals::ModelPreflight.check_model!(role, model)
    end
    check_connections!
  end

  def perform(&)
    check_setup!
    @started_at = Time.current
    Captain::Evals::SimulatedChat.install!
    Captain::Evals::CaseRunner.failed_decisions.value = 0
    create_shared_tag!
    finished = with_environment { play_all(&) }
    @results = @selected.map do |suite, chat_case|
      repeats = finished.select { |item| item[:suite] == suite.name && item[:id] == chat_case['id'] }.sort_by { |item| item[:repeat] }
      { suite: suite.name, case: chat_case, repeats: repeats, passed: repeats.count { |item| item[:pass] } }
    end
    self
  end

  # A chat with a known issue is played and reported, but it cannot block a release that did not cause it.
  # Played on its own, to try a fix, it does count.
  def known_issues
    known = results.select { |result| result[:case]['known_issue'] }
    known.size == results.size ? [] : known
  end

  def counted = results - known_issues
  def pass_rate = counted.sum { |result| result[:passed] }.fdiv(counted.size * repeat)

  # Why this version should not be released; empty when it may be.
  def blockers
    failed = counted.select { |result| result[:case]['must_pass'] && result[:passed] < repeat }
    reasons = failed.map { |result| "#{result[:case]['id']} #{result[:case]['title']} (#{result[:passed]}/#{repeat})" }
    reasons << "only #{percent(pass_rate)} of all chats passed, #{percent(min_pass)} are needed" if pass_rate < min_pass
    reasons
  end

  def passed? = blockers.empty?

  # Selected chats or suites say nothing about the others.
  def verdict
    return 'DO NOT RELEASE' unless passed?

    @only || (Captain::Evals::ChatSuite.names - suites.map(&:name)).any? ? 'SELECTED CHATS OK' : 'RELEASE OK'
  end

  # Share of chats that did well on each question the grader asks about every chat.
  def quality
    graded = results.flat_map { |result| result[:repeats] }.flat_map { |item| item[:checks] }.group_by { |check| check[:name] }
    Captain::Evals::Grader::STANDARD.keys.filter_map do |name|
      checks = graded[name]
      [name, checks.count { |check| check[:pass] }.fdiv(checks.size)] if checks.present?
    end.to_h
  end

  # Chats that passed more often in the run given as the baseline.
  def regressions
    before = Array(baseline&.dig('results')).index_by { |result| result['id'] }
    results.select do |result|
      old = before[result[:case]['id']]
      old && result[:passed].fdiv(repeat) < old['passed'].fdiv(old['repeats'])
    end
  end

  private

  def check_connections!
    raise setup_error('PARALLEL has to be at least 1') unless @parallel.positive?

    needed = (@parallel * CONNECTIONS_PER_CHAT) + 1
    return if @parallel == 1 || connections >= needed

    raise setup_error("#{@parallel} chats at once need #{needed} database connections: set RAILS_MAX_THREADS=#{needed} or a lower PARALLEL")
  end

  def connections = ActiveRecord::Base.connection_pool.size
  def setup_error(message) = Captain::Evals::Run::SetupError.new(message)
  def percent(share) = "#{(share * 100).round}%"

  # Every handoff adds this tag, whose name is unique in the whole database. Created inside the long transaction of one chat, it
  # would block the handoffs of all others.
  def create_shared_tag! = ActsAsTaggableOn::Tag.find_or_create_by!(name: Captain::Conversation::OwnershipService::NEEDS_HUMAN_LABEL)

  def play_all
    waiting = Queue.new
    @selected.each { |suite, chat_case| repeat.times { |index| waiting << [suite, chat_case, index + 1] } }
    waiting.close
    finished = Queue.new
    workers = Array.new([@parallel, waiting.size].min) { worker(waiting, finished) }
    Array.new(chats) do
      item = finished.pop
      raise item if item.is_a?(Exception)

      item.tap { yield item if block_given? }
    end
  ensure
    # After an error or Ctrl-C the running chats end, but no new one starts.
    waiting&.clear
    workers&.each(&:join)
  end

  def worker(waiting, finished)
    Thread.new do
      while (next_chat = waiting.pop)
        finished << Rails.application.executor.wrap { play(*next_chat) }
      end
    rescue Exception => e # rubocop:disable Lint/RescueException
      # A worker that just died would leave the run waiting forever.
      finished << e
    end
  end

  # A model that fails or answers nonsense says nothing about the assistant, so that step gets a second try: the chat until it is
  # finished, then only its grades. A finished chat is never replaced by another one, because its failed checks count.
  def play(suite, chat_case, number)
    errors = []
    chat = {}
    finished = twice(errors) { finish(chat.replace(Captain::Evals::SimulatedChat.new(suite: suite, test_case: chat_case).run)) }
    checks = finished ? chat[:facts].checks(chat_case.fetch('expect', {})) : []
    grades = twice(errors) { Captain::Evals::Grader.new(suite: suite, chat_case: chat_case).grade(chat[:screen], chat[:facts].to_s) } if finished
    { suite: suite.name, id: chat_case['id'], title: chat_case['title'], repeat: number, retried: errors.first,
      **observed(chat), **judged(checks, grades), error: (errors.last if grades.blank?) }
  end

  # Without grades the chat is blocked, which counts as failed.
  def judged(checks, grades)
    all = checks + grades.to_a
    { checks: all, blocked: grades.blank?, pass: grades.present? && all.all? { |check| check[:pass] || !check[:required] } }
  end

  def finish(chat) = chat[:error] ? raise(ChatError, chat[:error]) : chat

  # The report lists the errors, which can also be bugs. Returns nil after the second one.
  def twice(errors)
    2.times do
      return yield
    rescue Captain::Evals::Run::SetupError
      raise
    rescue StandardError => e
      errors << (e.is_a?(ChatError) ? e.message : "#{e.class.name}: #{e.message}".truncate(300))
    end
    nil
  end

  def observed(chat)
    { screen: chat[:screen].to_s, facts: chat[:facts].to_h, llm_calls: chat[:llm_calls].to_i,
      models: chat.slice(:router_model, :direct_model, :action_model, :decision_model) }
  end

  def with_environment
    previous = ENVIRONMENT.keys.index_with { |key| ENV.fetch(key, nil) }
    ENVIRONMENT.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous&.each { |key, value| ENV[key] = value }
  end
end
