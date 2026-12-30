module Captain::Assistant::RunnerCallbacksHelper
  # Most model turns take one to three seconds. A stuck one must not keep a visitor waiting for minutes.
  MODEL_TURN_TIMEOUT = 25
  MODEL_TURN_RETRIES = 1

  private

  def limit_model_time(chat)
    return unless chat.respond_to?(:with_context)

    chat.with_context(RubyLLM.context do |config|
      config.request_timeout = MODEL_TURN_TIMEOUT
      config.max_retries = MODEL_TURN_RETRIES
    end)
  end

  def prepare_agent_chats(runner)
    runner.on_chat_created do |chat, agent_name, _model, run_context|
      limit_model_time(chat)
      # An agent may return to the assistant, but no second workflow starts in this turn.
      scenario = agent_name.start_with?("#{Captain::Scenario::HANDOFF_KEY_PREFIX}_")
      keep_scenario(chat) if scenario && run_context.context[:captain_agent_started]
      run_context.context[:captain_agent_started] = true
      run_context.context[:captain_scenario_started] = true if scenario
      next unless run_context.context[:captain_scenario_started] || run_context.context.dig(:state, :scenario_reset)

      chat.tools.delete_if { |key, _| key.to_s.start_with?("#{Captain::Scenario::HANDOFF_TOOL_PREFIX}scenario_") }
    end
  end

  # The assistant just passed this message to the scenario and the customer said nothing since, so there is no reason to give it
  # back. Models did, half of the time, and the steps the merchant set up were skipped. It has all tools of the assistant.
  def keep_scenario(chat)
    chat.tools.delete_if { |key, _| key.to_s.start_with?(Captain::Scenario::HANDOFF_TOOL_PREFIX) }
  end

  def add_callbacks_to_runner(runner)
    runner = add_agent_thinking_callback(runner) if @callbacks[:on_agent_thinking]
    runner = add_tool_start_callback(runner) if @callbacks[:on_tool_start]
    runner = add_tool_complete_callback(runner) if @callbacks[:on_tool_complete]
    runner = add_agent_handoff_callback(runner) if @callbacks[:on_agent_handoff]
    runner
  end

  def register_trace_input_callback(runner)
    runner.on_agent_thinking do |_agent_name, _input, context_wrapper|
      tracing = context_wrapper&.context&.dig(:__otel_tracing)
      next unless tracing

      trace_input = context_wrapper.context[:captain_v2_trace_current_input]
      tracing[:pending_llm_input] = trace_input if trace_input.present?
    end
  end

  def add_agent_thinking_callback(runner)
    runner.on_agent_thinking do |*args|
      @callbacks[:on_agent_thinking].call(*args)
    rescue StandardError => e
      Rails.logger.warn "[Captain] Callback error for agent_thinking: #{e.message}"
    end
  end

  def add_tool_start_callback(runner)
    runner.on_tool_start do |*args|
      @callbacks[:on_tool_start].call(*args)
    rescue StandardError => e
      Rails.logger.warn "[Captain] Callback error for tool_start: #{e.message}"
    end
  end

  def add_tool_complete_callback(runner)
    runner.on_tool_complete do |*args|
      @callbacks[:on_tool_complete].call(*args)
    rescue StandardError => e
      Rails.logger.warn "[Captain] Callback error for tool_complete: #{e.message}"
    end
  end

  def add_agent_handoff_callback(runner)
    runner.on_agent_handoff do |*args|
      @callbacks[:on_agent_handoff].call(*args)
    rescue StandardError => e
      Rails.logger.warn "[Captain] Callback error for agent_handoff: #{e.message}"
    end
  end
end
