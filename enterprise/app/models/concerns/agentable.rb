module Concerns::Agentable
  extend ActiveSupport::Concern

  DEFAULT_TEMPERATURE = 0.5

  def agent(runtime_configuration: nil, runtime_agent_name: nil, response_schema: nil)
    Agents::Agent.new(
      name: runtime_agent_name || agent_name,
      instructions: ->(context) { agent_instructions(context, runtime_configuration: runtime_configuration) },
      tools: agent_tools,
      model: agent_model,
      temperature: temperature.presence&.to_f || DEFAULT_TEMPERATURE,
      response_schema: response_schema || agent_response_schema,
      headers: Llm::TenantTracking.headers(account_id: account.id, feature: 'assistant')
    )
  end

  def agent_instructions(context = nil, prompt_template: template_name, runtime_configuration: nil)
    enhanced_context = runtime_prompt_context(prompt_context, runtime_configuration)
    enhanced_context = apply_segment_rules(enhanced_context, context)
    enhanced_context = enhanced_context.merge(context_state_context(context)) if context

    Captain::PromptRenderer.render(prompt_template, enhanced_context.with_indifferent_access)
  end

  def agent_model
    route = Llm::FeatureRouter.resolve(feature: 'assistant', account: account)
    return route[:model] if route[:source] == :account_override || account&.feature_enabled?('captain_integration_v2')

    installation_model.presence || route[:model]
  end

  private

  def apply_segment_rules(prompt, context)
    return prompt unless is_a?(Captain::Assistant) || is_a?(Captain::Scenario)

    owner = is_a?(Captain::Scenario) ? assistant : self
    return prompt if owner.config['rule_segments'].blank?

    state = context ? context.context.fetch(:state, {}) : {}
    contact = owner.account.contacts.find_by(id: state.dig(:contact, :id))
    Captain::SegmentRules.new(owner, contact).apply(prompt)
  end

  def runtime_prompt_context(context, runtime_configuration)
    return context unless runtime_configuration

    runtime_configuration.prompt_context_for(self, context)
  end

  def context_state_context(context)
    state = context.context[:state] || {}
    attrs = Captain::Assistant::PromptContext.from_state(state)
    attrs[:tools] = without_handoff_tool if state[:handoff_tool_disabled] && respond_to?(:resolved_tools)
    attrs
  end

  def without_handoff_tool
    Array(resolved_tools).reject { |tool| (tool[:id] || tool['id']) == 'handoff' }
  end

  def agent_name
    raise NotImplementedError, "#{self.class} must implement agent_name"
  end

  def template_name
    self.class.name.demodulize.underscore
  end

  def agent_tools
    []  # Default implementation, override if needed
  end

  def installation_model
    InstallationConfig.find_by(name: 'CAPTAIN_OPEN_AI_MODEL')&.value
  end

  def agent_response_schema(suggested_replies: false, max_suggested_replies: 3, product_cards: false)
    Captain::ResponseSchema.for(
      suggested_replies: suggested_replies,
      max_suggested_replies: max_suggested_replies,
      product_cards: product_cards
    )
  end

  def prompt_context
    raise NotImplementedError, "#{self.class} must implement prompt_context"
  end
end
