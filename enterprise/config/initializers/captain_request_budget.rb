# Only scoped Captain work is metered. Insert inside RubyLLM's retry middleware so
# a retry, an agent tool continuation and a router call each reserve separately.
require 'ruby_llm'

module CaptainRequestBudget
  class Middleware < Faraday::Middleware
    def call(env)
      guard = Captain::Conversation::AutomationGuard.current
      return @app.call(env) unless guard

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      guard.request { @app.call(env) }.tap { |response| log_duration(started, response) }
    end

    private

    # Sizes and times only, never the text of a request or reply.
    def log_duration(started, response)
      elapsed = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
      body = response.body.is_a?(Hash) ? response.body : {}
      usage = body['usage'].to_h
      Rails.logger.info "[Captain][ModelRequest] duration_ms=#{elapsed} model=#{body['model']} input_tokens=#{usage['prompt_tokens']} " \
                        "cached_tokens=#{usage.dig('prompt_tokens_details', 'cached_tokens')} output_tokens=#{usage['completion_tokens']} " \
                        "reasoning_tokens=#{usage.dig('completion_tokens_details', 'reasoning_tokens')}"
    end
  end

  private

  def setup_middleware(faraday)
    faraday.use Middleware
    super
  end
end

RubyLLM::Connection.prepend(CaptainRequestBudget)
