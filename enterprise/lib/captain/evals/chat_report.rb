# Writes a finished chat run as a Markdown report for the release and a JSON record, which can be the BASELINE of a later run.
class Captain::Evals::ChatReport
  def initialize(run, out_dir:)
    @run = run
    @out_dir = Pathname.new(out_dir)
  end

  def write
    FileUtils.mkdir_p(@out_dir)
    base = @out_dir.join("chats-#{@run.started_at.utc.strftime('%Y%m%dT%H%M%SZ')}")
    File.write("#{base}.md", markdown)
    File.write("#{base}.json", JSON.pretty_generate(record))
    ["#{base}.md", "#{base}.json"]
  end

  def markdown
    sections = [header, blockers, quality, regressions, known_issues, retried, table, *failed_chats]
    "#{sections.compact.join("\n\n")}\n"
  end

  def record
    {
      verdict: @run.verdict, passed: @run.passed?, pass_rate: @run.pass_rate.round(3), blockers: @run.blockers,
      quality: @run.quality.transform_values { |share| share.round(3) },
      revision: revision, started_at: @run.started_at.utc.iso8601, models: models, suites: @run.suites.to_h { |suite| [suite.name, suite.sha256] },
      results: @run.results.map { |result| result_record(result) }
    }
  end

  private

  def header
    <<~TEXT.strip
      # Simulated customer chats: #{@run.verdict}

      - Chats passed: **#{percent(@run.pass_rate)}** of #{@run.counted.size * @run.repeat} (at least #{percent(@run.min_pass)} needed)#{uncounted}
      - Suites: #{@run.suites.map(&:name).join(', ')}, #{@run.repeat} times each
      - Revision: `#{revision}`
      - Models: #{models.map { |role, model| "#{role} `#{model}`" }.join(', ')}
      - Model calls of the assistant: #{repeats.sum { |item| item[:llm_calls] }}; decision requests that failed: #{Captain::Evals::CaseRunner.failed_decisions.value}
    TEXT
  end

  def uncounted
    "; #{@run.known_issues.size * @run.repeat} more have a known issue and are not counted" if @run.known_issues.any?
  end

  def blockers
    "## Why not to release\n\n#{list(@run.blockers)}" if @run.blockers.any?
  end

  def quality
    rows = @run.quality.map { |name, share| "| #{name} | #{percent(share)} |" }
    ['## Quality', "| The assistant is… | Chats |\n|---|---|\n#{rows.join("\n")}"].join("\n\n") if rows.any?
  end

  def regressions
    worse = @run.regressions.map { |result| "#{result[:case]['id']} #{result[:case]['title']}" }
    "## Worse than the baseline\n\n#{list(worse)}" if worse.any?
  end

  def known_issues
    lines = @run.known_issues.map do |result|
      state = result[:passed] == @run.repeat ? '**passes now: remove `known_issue`**' : "#{result[:passed]}/#{@run.repeat}"
      "#{result[:case]['id']} #{result[:case]['title']} (#{state}): #{result[:case]['known_issue']}"
    end
    "## Known issues, not counted\n\n#{list(lines)}" if lines.any?
  end

  def retried
    lines = repeats.select { |item| item[:retried] }.map { |item| "#{item[:id]}: #{item[:retried]}" }
    "## Tried again after an error\n\n#{list(lines)}" if lines.any?
  end

  def table
    rows = @run.results.map do |result|
      failed = result[:repeats].flat_map { |item| [('blocked' if item[:blocked]), *failures(item).pluck(:name)] }.compact.uniq
      "| #{result[:case]['id']} | #{result[:case]['title']}#{' **(must pass)**' if result[:case]['must_pass']} | " \
        "#{result[:passed]}/#{@run.repeat} | #{failed.join(', ')} |"
    end
    "## All chats\n\n| Id | Chat | Passed | Failed checks |\n|---|---|---|---|\n#{rows.join("\n")}"
  end

  # One transcript for each chat that did not pass every time. The invented businesses make them safe to paste.
  def failed_chats
    @run.results.reject { |result| result[:passed] == @run.repeat }.map do |result|
      item = result[:repeats].find { |repeat| !repeat[:pass] }
      reasons = [("blocked: #{item[:error]}" if item[:blocked]), *failures(item).map { |check| "**#{check[:name]}**: #{check[:detail]}" }].compact
      "## #{result[:case]['id']}: #{result[:case]['title']}\n\n#{list(reasons)}\n\n```text\n#{item[:screen].gsub('```', "'''")}\n```"
    end
  end

  # What failed the chat comes first, then the style.
  def failures(item) = item[:checks].reject { |check| check[:pass] }.sort_by { |check| check[:required] ? 0 : 1 }

  def result_record(result)
    { id: result[:case]['id'], suite: result[:suite], title: result[:case]['title'], must_pass: result[:case]['must_pass'] == true,
      passed: result[:passed], repeats: @run.repeat,
      chats: result[:repeats].map { |item| item.slice(:repeat, :pass, :blocked, :error, :retried, :facts, :llm_calls, :screen, :checks) } }
  end

  def repeats = @run.results.flat_map { |result| result[:repeats] }

  def models
    bot = repeats.pluck(:models).find(&:present?).to_h.transform_keys { |key| key.to_s.delete_suffix('_model') }
    bot.merge('customer' => Captain::Evals::Customer.model, 'grader' => Captain::Evals::Grader.model)
  end

  def revision = ENV['IMAGE_TAG'].presence || GIT_HASH[0, 12]
  def percent(share) = "#{(share * 100).round}%"
  def list(items) = items.map { |item| "- #{item}" }.join("\n")
end
