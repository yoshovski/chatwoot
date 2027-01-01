require 'agents'
require 'agents/instrumentation'

class Captain::Assistant::AgentRunnerService # rubocop:disable Metrics/ClassLength
  prepend Captain::Assistant::ResponseTracing
  include Captain::Assistant::RunnerCallbacksHelper
  include Captain::Assistant::AgentRunResponse
  include Captain::Assistant::LocalizedResponse
  include Captain::Assistant::RunnerInstrumentationHelper
  include Captain::Assistant::TracePayloadHelper
  include Captain::Assistant::RunnerStateHelper
  include Captain::Assistant::TieredRoutingHelper

  attr_reader :last_run_result

  REPLY_SUGGESTION_SOURCE = 'copilot_reply_suggestion'.freeze
  RunOptions = Data.define(:callbacks, :source, :responding_to_message_id, :runtime_configuration) do
    def initialize(callbacks: {}, source: nil, responding_to_message_id: nil, runtime_configuration: nil)
      super
    end
  end

  # Keep request-scoped behavior in RunOptions so the runner's core dependencies stay stable.
  def initialize(assistant:, conversation: nil, run_options: RunOptions.new)
    @assistant = assistant
    @conversation = conversation
    @callbacks = run_options.callbacks
    @source = run_options.source
    @responding_to_message_id = run_options.responding_to_message_id
    @runtime_configuration = run_options.runtime_configuration

    @handoff_tool_called = false
    @handoff_tool_completed = false
  end

  def generate_response(message_history: [])
    message_to_process, context = run_payload(message_history)
    context[:state][:turn] = turn_signals(context, message_to_process)
    add_page_facts(context[:state])
    @last_run_result = run_response(message_to_process, context)
    validate_agent_result!(@last_run_result)
    Captain::Leads::QuestionBudget.new(@assistant, @conversation).enforce!(@last_run_result) if @assistant.leads_enabled?

    finalize_response(@last_run_result, message_to_process)
  rescue StandardError => e
    # In rake/local runs, conversation may not be present, so account is optional here.
    ChatwootExceptionTracker.new(e, account: @conversation&.account).capture_exception
    Rails.logger.error "[Captain V2] AgentRunnerService error: #{e.class.name}"
    Rails.logger.error e.backtrace.join("\n")

    error_response(e)
  end

  def response_discarded? = @response_discarded == true

  def handoff_completed? = @handoff_tool_completed == true

  private

  def build_context(message_history)
    conversation_history = message_history.map do |msg|
      content = msg[:content]
      # Preserve multimodal arrays (with image_url entries) as-is for the runner to restore with attachments.
      # Only extract text from non-array formats (hashes from agent structured output, plain strings).
      content = extract_text_from_content(content) unless content.is_a?(Array)

      {
        role: msg[:role].to_sym,
        content: content,
        agent_name: msg[:agent_name]
      }.merge(msg.slice(:message_id, :source_digest, :scenario_progress))
    end
    reset_resolved_scenario_attribution!(conversation_history)
    state = build_state
    state[:first_ai_reply] = @first_ai_reply = first_ai_reply?(conversation_history)

    {
      session_id: "#{@assistant.account_id}_#{@conversation&.display_id}",
      conversation_history: conversation_history,
      state: state
    }
  end

  def reset_resolved_scenario_attribution!(history)
    if waiting_for_human?
      history.each { |message| message[:agent_name] = nil }
      return
    end

    boundary_index = history.rindex do |message|
      message[:role] == :assistant && message[:content] == Captain::Conversation::MessageHistoryBuilderService::RESOLUTION_MARKER
    end
    return unless boundary_index

    history.take(boundary_index + 1).each { |message| message[:agent_name] = nil }
  end

  def extract_last_user_message(message_history)
    last_user_msg = message_history.reverse.find { |msg| msg[:role] == 'user' }
    return '' if last_user_msg.blank?

    content = last_user_msg[:content]
    return extract_text_from_content(content) unless content.is_a?(Array)

    text, attachments = Captain::OpenAiMessageBuilderService.extract_text_and_attachments(content)
    return text if attachments.blank?

    RubyLLM::Content.new(text, attachments)
  end

  def message_history_without_last_user_message(message_history)
    last_user_index = message_history.rindex { |msg| msg[:role] == 'user' }
    return message_history if last_user_index.nil?

    message_history.reject.with_index { |_msg, index| index == last_user_index }
  end

  def extract_text_from_content(content)
    # Handle structured output from agents
    if content.is_a?(Hash)
      response_text = Captain::Assistant::ResponseParts.from_response(content).plain_text
      return response_text.presence || content.to_s
    end

    return content unless content.is_a?(Array)

    text_parts = content.select { |part| part[:type] == 'text' }.pluck(:text)
    text_parts.join(' ')
  end

  def build_and_wire_agents
    return [reply_suggestion_agent] if reply_suggestion?

    return default_agent_graph unless @runtime_configuration

    assistant_agent = build_assistant_agent(runtime_configuration: @runtime_configuration)
    scenario_agents = @runtime_configuration.scenarios.map do |scenario|
      build_scenario_agent(
        scenario,
        runtime_configuration: @runtime_configuration,
        runtime_agent_name: @runtime_configuration.agent_name_for(scenario)
      )
    end

    wire_agents(assistant_agent, scenario_agents)
  end

  def default_agent_graph
    assistant_agent = build_assistant_agent
    scenario_agents = @assistant.scenarios.enabled.filter_map do |scenario|
      next if scenario.account_id != @assistant.account_id

      build_scenario_agent(scenario)
    end

    wire_agents(assistant_agent, scenario_agents)
  end

  def build_scenario_agent(scenario, runtime_configuration: nil, runtime_agent_name: nil)
    agent = scenario.agent(
      runtime_configuration: runtime_configuration,
      runtime_agent_name: runtime_agent_name,
      response_schema: response_schema_for_runner
    )
    if scenario_progress.pending?(scenario)
      allowed = [Captain::Tools::FaqLookupTool, Captain::Tools::CatalogProductSearchTool, Captain::Tools::HandoffTool]
      agent = agent.clone(tools: agent.tools.select { |tool| allowed.any? { |klass| tool.is_a?(klass) } })
    end
    restrict_tools(agent)
  end

  def scenario_progress
    @scenario_progress ||= Captain::Conversation::ScenarioProgress.new(@assistant, @conversation)
  end

  def build_assistant_agent(runtime_configuration: nil)
    agent = @assistant.agent(
      runtime_configuration: runtime_configuration,
      response_schema: response_schema_for_runner
    )
    restrict_tools(agent)
  end

  def restrict_tools(agent)
    tools = agent.tools.reject do |tool|
      case tool
      when Captain::Tools::HandoffTool then waiting_for_human? || handoff_kept?
      when Captain::Tools::TrackOrderTool then !order_identity_supplied?
      else false
      end
    end
    tools.size == agent.tools.size ? agent : agent.clone(tools: tools)
  end

  def order_identity_supplied?
    return false unless @conversation && @conversation.account_id == @assistant.account_id

    Captain::Conversation::OrderIdentity.new(account_id: @assistant.account_id, conversation_id: @conversation.id,
                                             message_id: @responding_to_message_id).supplied?
  end

  def suggested_replies_enabled?
    return false if reply_suggestion?
    return false if waiting_for_human?

    @assistant.suggested_replies?
  end

  def product_cards_enabled?
    return false if reply_suggestion?

    @assistant.product_cards?
  end

  def response_schema_for_runner
    Captain::ResponseSchema.for(
      suggested_replies: suggested_replies_enabled?,
      max_suggested_replies: @assistant.max_suggested_replies,
      product_cards: product_cards_enabled?,
      lead_capture: @assistant.leads_enabled?,
      separate_parts: !reply_suggestion? && @assistant.separate_parts_requested?,
      welcome: ai_welcome?,
      follow_up: Captain::ResponseSchema.v2?(@assistant.account_id),
      contact_form: contact_form_possible?,
      if_quiet: nudge_possible?,
      usual_wait: usual_wait
    )
  end

  # The handoff itself shows the form; this is for the replies after it, while no colleague has answered.
  def contact_form_possible?
    return @contact_form_possible if defined?(@contact_form_possible)

    @contact_form_possible = !reply_suggestion? && website_chat? && waiting_for_human? &&
                             Captain::Conversation::ContactCaptureService.new(conversation: @conversation, assistant: @assistant).may_show_form_again?
  end

  # The shorter of the two, so that "longer" never promises more time than a visitor gets.
  def usual_wait
    [Captain::Behaviour.widget_check_in_awaiting_seconds(@assistant), Captain::Behaviour.widget_check_in_completed_seconds(@assistant)].min
  end

  # Part of schema v2, and only where it can be shown: a website chat, also while the visitor waits for a colleague.
  def nudge_possible?
    return false unless Captain::ResponseSchema.v2?(@assistant.account_id)
    return false if reply_suggestion? || !website_chat?

    @assistant.config['widget_attention_enabled'] != false && Captain::ReplyPolicy.new(@assistant).optional?
  end

  def website_chat? = @conversation&.inbox&.web_widget? == true

  def waiting_for_human?
    return false unless @conversation

    ownership_service.waiting?
  end

  # The assistant keeps the conversation instead of handing off while the team is online or offline.
  def handoff_kept?
    @conversation.present? && handoff_policy.keep?
  end

  def handoff_policy
    @handoff_policy ||= Captain::Conversation::HandoffPolicy.new(assistant: @assistant, conversation: @conversation)
  end

  def ownership_service
    @ownership_service ||= Captain::Conversation::OwnershipService.new(
      conversation: @conversation,
      assistant: @assistant
    )
  end

  def reply_suggestion_agent
    agent = @assistant.agent
    agent.clone(
      instructions: ->(context) { @assistant.agent_instructions(context, prompt_template: 'copilot_reply_suggestion') },
      tools: agent.tools.select { |tool| available_in_reply_suggestion?(tool) }
    )
  end

  def available_in_reply_suggestion?(tool)
    return true if tool.is_a?(Captain::Tools::FaqLookupTool)

    tool.is_a?(Captain::Tools::HttpTool) && tool.available_in_reply_suggestion?
  end

  def reply_suggestion? = @source == REPLY_SUGGESTION_SOURCE

  def runner
    @runner ||= begin
      configured_runner = Agents::Runner.with_agents(*build_and_wire_agents)
      prepare_agent_chats(configured_runner)
      configured_runner = add_usage_metadata_callback(configured_runner)
      configured_runner = add_callbacks_to_runner(configured_runner) if @callbacks.any?
      install_instrumentation(configured_runner)
      configured_runner
    end
  end

  def add_page_facts(state)
    return if reply_suggestion? || @conversation.nil?

    Captain::Assistant::PageFacts.new(@assistant, @conversation, @responding_to_message_id).add_to(state)
  end

  def turn_signals(context, message)
    Captain::Assistant::TurnSignals.new(conversation: @conversation, history: Captain::Assistant::IntentRouter.recent_history(context),
                                        message: message, responding_to_message_id: @responding_to_message_id).to_h
  end

  def run_payload(message_history)
    message_to_process = extract_last_user_message(message_history)
    context = build_context(message_history_without_last_user_message(message_history))
    transition = scenario_progress.restore!(context[:conversation_history], message_to_process)
    context[:state][:scenario_reset] = true if transition == :reset
    context[:state][:scenario_resumed] = true if transition == :resumed
    if !reply_suggestion? && Captain::Conversation::CustomerLocale.configured?(@assistant)
      text = message_to_process.is_a?(RubyLLM::Content) ? message_to_process.text : message_to_process
      history = Captain::Assistant::IntentRouter.recent_history(context)
      context[:state][Captain::Conversation::CustomerLocale::STATE_KEY] = Captain::Conversation::CustomerLocale.resolve(
        conversation: @conversation, assistant: @assistant, customer_message: text, history: history
      )
    end
    enrich_context_with_trace_payload!(context, message_history, message_to_process) unless @assistant.shopify_order_tracking_available?
    [message_to_process, context.merge(captain_memory_source_history: message_history)]
  end
end
