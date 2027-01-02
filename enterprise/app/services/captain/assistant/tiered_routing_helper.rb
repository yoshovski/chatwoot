module Captain::Assistant::TieredRoutingHelper
  def self.mode_for(account_id)
    accounts = ENV.fetch('CAPTAIN_INTENT_ROUTING_ACCOUNT_IDS', '').split(',').map(&:strip).reject(&:empty?)
    return 'off' if accounts.any? && accounts.exclude?(account_id.to_s)

    ENV.fetch('CAPTAIN_INTENT_ROUTING_MODE', 'off')
  end

  private

  def run_response(message, context)
    if @assistant.config['knowledge_brief_enabled'] == true && @assistant.published_knowledge_context.present?
      tool_context = Agents::ToolContext.new(run_context: Agents::RunContext.new(context))
      Captain::Knowledge::BriefEvidence.new(@assistant).perform(tool_context)
    end
    context = prepare_memory_context(context) if @conversation && routing_mode.in?(%w[shadow on])
    Captain::Assistant::TieredLlmClient.measure('response', @assistant) do
      routed_response(message, context) || runner.run(message, context: action_context(context), max_turns: 10)
    end
  end

  def prepare_memory_context(context)
    return context if context[:state][:scenario_reset] || context[:state][:scenario_resumed]

    source = context[:captain_memory_source_history]
    return context unless source&.all? { |entry| entry[:message_id] }

    prepared = Captain::Conversation::MemoryContextService.new(conversation: @conversation, assistant: @assistant).prepare(history: source)
    context[:state][:conversation_memory] = prepared[:memory]
    context[:memory_history] = message_history_without_last_user_message(prepared[:history])
    context[:memory_usable] = prepared[:usable]
    context
  end

  def action_context(context)
    state = context[:state].except(:conversation_memory)
    state[:generation_model] = action_model if action_model
    return context.merge(state: state) unless routing_mode == 'on' && action_memory_enabled?(context)

    context.merge(conversation_history: context[:memory_history], state: context[:state].merge(state).merge(
      conversation_memory: context[:state][:conversation_memory], use_compacted_history: true
    ))
  end

  def action_model = (ENV['CAPTAIN_ACTION_MODEL'].presence if routing_mode == 'on')

  def action_memory_enabled?(context)
    ENV.fetch('CAPTAIN_ACTION_MEMORY_ENABLED', 'false') == 'true' && context[:memory_usable] == true
  end

  def wire_agents(assistant_agent, scenario_agents)
    assistant_agent = configure_action_agent(assistant_agent)
    scenario_agents = scenario_agents.map { |agent| configure_action_agent(agent) }
    assistant_agent.register_handoffs(*scenario_agents) if scenario_agents.any?
    scenario_agents.each { |scenario_agent| scenario_agent.register_handoffs(assistant_agent) }

    [assistant_agent] + scenario_agents
  end

  def configure_action_agent(agent)
    if action_model
      Llm::Config.initialize!
      agent = agent.clone(model: action_model, provider: :openai, assume_model_exists: true)
    end
    return agent unless ENV.fetch('CAPTAIN_ACTION_MEMORY_ENABLED', 'false') == 'true' && routing_mode == 'on' && @conversation

    agent.clone(tools: agent.tools + [Captain::Tools::ConversationMemoryLookupTool.new(@assistant)])
  end

  def routing_mode
    return 'off' if reply_suggestion?

    Captain::Assistant::TieredRoutingHelper.mode_for(@assistant.account_id)
  end

  def record_route_trace(route, mode)
    return unless ChatwootApp.otel_enabled?

    OpenTelemetry::Trace.current_span.set_attribute('langfuse.observation.metadata.intent', route.fetch('intent'))
    OpenTelemetry::Trace.current_span.set_attribute('langfuse.observation.metadata.routing_mode', mode)
    OpenTelemetry::Trace.current_span.set_attribute('langfuse.observation.metadata.routing_reason', route.fetch('reason'))
  end

  def record_route(route, mode, context)
    context[:state].merge!(intent_routing_reason: route.fetch('reason'), customer_language: route['language'])
    record_route_trace(route, mode)
    history = Captain::Assistant::IntentRouter.recent_history(context)
    Rails.logger.info "[Captain][IntentRouting] intent=#{route.fetch('intent')} reason=#{route.fetch('reason')} " \
                      "assistant_id=#{@assistant.id} conversation_id=#{@conversation&.id || 'none'} mode=#{mode} " \
                      "history_messages=#{history.size} history_tokens=#{Captain::Conversation::ContextBudget.tokens(history)}"
  end

  # Only on the web widget: other channels keep one message. Playground runs have no conversation.
  def early_welcome_wanted? = ai_welcome? && @conversation&.inbox&.web_widget? == true

  # The router's welcome goes out as its own message while retrieval, the catalog and the action agent work. The main
  # reply then knows the visitor was welcomed: no welcome field in its schema, no greeting in its prompt or its plan.
  # Without a welcome (routing skipped, a bypass, the router left it out) the main reply welcomes as before.
  def post_early_welcome(route, context)
    return unless route['welcome'] && Captain::Reply::EarlyWelcome.post(
      assistant: @assistant, conversation: @conversation, text: route['welcome'], responding_to_message_id: @responding_to_message_id
    )

    @first_ai_reply = false
    context[:state].merge!(first_ai_reply: false, welcomed_early: true)
  end

  def routed_response(message, context)
    mode = routing_mode
    return unless mode.in?(%w[shadow on])

    route = Captain::Assistant::IntentRouter.new(assistant: @assistant, conversation: @conversation, runtime_configuration: @runtime_configuration,
                                                 welcome: mode == 'on' && early_welcome_wanted?)
                                            .classify(message: message, context: context)
    record_route(route, mode, context)
    post_early_welcome(route, context)
    return if mode == 'shadow'
    return Captain::Assistant::PrefetchedEvidence.new(@assistant).add_to(context, route['lookup']) if route['intent'] == 'action_agent'

    service = Captain::Assistant::DirectResponseService.new(
      assistant: @assistant, response_schema: response_schema_for_runner, runtime_configuration: @runtime_configuration
    )
    check = Captain::Conversation::HandoffCheck.new(@assistant, @conversation, @responding_to_message_id)
    result = check.keep(service.run(message: message, context: context, route: route))
    @response_discarded = newer_customer_message_arrived? if message_burst_protection_active?
    result
  rescue StandardError => e
    Rails.logger.warn "[Captain][IntentRouting] fallback=action_agent reason=direct_pipeline_error error=#{e.class.name}"
    nil
  end
end
