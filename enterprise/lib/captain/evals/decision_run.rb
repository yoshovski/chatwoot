# Asks the decision model the questions of production about invented messages in many languages (decisions.yml) and counts the right
# answers. It takes seconds and costs cents, so it is the first check of another model or another wording.
class Captain::Evals::DecisionRun
  FILE = Rails.root.join('enterprise/lib/captain/evals/decisions.yml')
  PARALLEL = 8
  ENVIRONMENT = { 'CAPTAIN_INTENT_ROUTING_MODE' => 'on', 'CAPTAIN_INTENT_ROUTING_ACCOUNT_IDS' => nil }.freeze
  Example = Data.define(:question, :language, :expected, :text, :context)

  attr_reader :results

  def self.examples
    YAML.safe_load_file(FILE).flat_map do |question, rows|
      rows.map { |language, expected, text, context| Example.new(question, language, expected, text, context.to_s) }
    end
  end

  def initialize(examples: self.class.examples)
    @examples = examples
    @assistant = Captain::Assistant.new(name: 'Decisions', account_id: 0)
  end

  def perform
    waiting = Queue.new
    @examples.each { |example| waiting << example }
    waiting.close
    previous = ENVIRONMENT.keys.index_with { |name| ENV.fetch(name, nil) }
    ENVIRONMENT.each { |name, value| ENV[name] = value }
    @results = Array.new(PARALLEL) { Thread.new { answer_all(waiting) } }.flat_map(&:value)
    self
  ensure
    previous&.each { |name, value| ENV[name] = value }
  end

  def summary = [*results.group_by { |row| row[:example].question }.sort.map { |question, rows| score(question, rows) }, speed]

  def mistakes
    results.select { |row| wrong?(row) }.map do |row|
      example = row[:example]
      "#{example.question} #{example.language}: expected #{example.expected}, got #{row[:answer].inspect}: #{example.text}"
    end
  end

  private

  def score(question, rows)
    silent, answered = rows.partition { |row| row[:answer].nil? }
    missed, alarms = answered.select { |row| wrong?(row) }.partition { |row| row[:example].expected }.map(&:size)
    "#{question}: #{answered.size - missed - alarms}/#{rows.size} right, #{missed} missed, #{alarms} false alarms, #{silent.size} without an answer"
  end

  def speed
    times = results.pluck(:ms).sort
    "half of the answers within #{times[times.size / 2]} ms, 95% within #{times[(times.size * 0.95).to_i]} ms"
  end

  def wrong?(row) = row[:answer] != row[:example].expected

  def answer_all(waiting)
    rows = []
    while (example = waiting.pop)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      answer = Rails.application.executor.wrap { ask(example) }
      rows << { example: example, answer: answer, ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round }
    end
    rows
  end

  # With all questions that production asks in the same call.
  def ask(example)
    questions, state = case example.question
                       when Captain::Reply::ClaimCheck::KEY then claim(example)
                       when Captain::Conversation::HandoffCheck::ID then handoff(example)
                       else visitor(example)
                       end
    Captain::Assistant::DecisionModel.new(@assistant).decide('decisions', questions, state)&.fetch(questions.keys.find do |id|
      id.to_s == example.question
    end)
  end

  def claim(example)
    [{ Captain::Reply::ClaimCheck::KEY => Captain::Reply::ClaimCheck::QUESTION },
     { assistant_message: example.text, really_happened: Captain::Reply::ClaimCheck::NOTHING }]
  end

  def handoff(example)
    [{ Captain::Conversation::HandoffCheck::ID => Captain::Conversation::HandoffCheck::QUESTION },
     { assistant_message: '', visitor_message: example.text, handoff_reason: example.context }]
  end

  def visitor(example)
    meaning = Captain::Conversation::VisitorMeaning
    return [meaning::QUESTIONS, { assistant_message: example.context, visitor_message: example.text }] unless example.question == 'quiet_rule'

    [meaning::QUESTIONS.merge(quiet_rule: meaning::QUIET_RULE),
     { assistant_message: 'It costs $49.', visitor_message: 'ok, and how big is it?', business_rules: example.text }]
  end
end
