# Only scoped Captain work is metered. Insert inside RubyLLM's retry middleware so
# a retry, an agent tool continuation and a router call each reserve separately.
require 'ruby_llm'

module CaptainRequestBudget
  class Middleware < Faraday::Middleware
    def call(env)
      guard = Captain::Conversation::AutomationGuard.current
      return @app.call(env) unless guard

      guard.request { @app.call(env) }
    end
  end

  private

  def setup_middleware(faraday)
    faraday.use Middleware
    super
  end
end

RubyLLM::Connection.prepend(CaptainRequestBudget)
