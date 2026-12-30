# The agent SDK creates tool spans explicitly; make that tool the active parent during its work.
module Captain::Tools::ExecutionTracing
  def execute(tool_context, **)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    in_tool_span(tool_context) { super }
  ensure
    elapsed = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
    Rails.logger.info "[Captain][Tool] name=#{self.class.name.demodulize} duration_ms=#{elapsed}"
  end

  private

  def in_tool_span(tool_context, &)
    return yield unless ChatwootApp.otel_enabled? && tool_context.respond_to?(:context)

    tracing = tool_context.context[:__otel_tracing]
    tool_span = tracing&.dig(:current_tool_span)
    return yield unless tool_span

    OpenTelemetry::Context.with_current(OpenTelemetry::Trace.context_with_span(tool_span), &)
  end
end
