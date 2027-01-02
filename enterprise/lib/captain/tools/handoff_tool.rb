class Captain::Tools::HandoffTool < Captain::Tools::BasePublicTool
  # LLM-selectable reasons are a subset of the outcome enum. System lifecycle
  # paths emit the remaining categories, such as usage limits and pending clarification.
  REASON_CATEGORIES = %w[customer_request missing_knowledge unsupported_request policy_restriction tool_failure].freeze

  description 'Hand off the conversation when a human colleague is needed. Always give a reason that helps the colleague.'
  params do
    string :reason, description: 'The reason why handoff is needed to help the colleague (optional)', required: false
    string :business_lead_type, description: 'For a confirmed business inquiry only: configured lead type; omit for viewer support', required: false
    string :business_lead_summary, description: 'Known business context for follow-up; do not invent qualification', required: false
    string :business_lead_fields_json, description: 'JSON object of known configured lead fields; omit unknown values', required: false
    string :reason_category, enum: REASON_CATEGORIES, description: 'Reporting category for why the handoff is needed'
  end

  # Agents::ToolWrapper reads `tool.class.params`, while ruby_llm treats a
  # no-argument call as a schema reset. Keep the compatibility fix local to the
  # only tool that uses ruby_llm's block schema DSL.
  def self.params(schema = nil, &)
    return params_schema_definition if schema.nil? && !block_given?

    super
  end

  ATTACHMENT_HANDOFF_ERROR = 'Cannot hand off for an attachment without a customer question. ' \
                             'Please ask the customer what they need help with regarding this attachment first.'.freeze

  CONTINUE_INTAKE = 'No live transfer was confirmed. Keep helping in chat. Use the visitor’s answer and ask for the next missing detail.'.freeze

  NOT_NEEDED = 'No colleague was called, because this needs none. Answer from the facts you have and say plainly what you do not know. ' \
               'Do not mention a colleague, the team or a transfer in this reply.'.freeze

  def perform(tool_context, reason: nil, reason_category: nil, **business_details)
    conversation = find_conversation(tool_context.state)
    return failure_result('Conversation not found', tool_context.state) unless conversation

    return CONTINUE_INTAKE if Captain::Conversation::HandoffPolicy.new(assistant: @assistant, conversation: conversation).keep?

    rejection = rejection_for(tool_context, conversation, reason_category, reason, business_details)
    return rejection if rejection

    # Log the handoff with reason
    log_tool_usage('tool_handoff', {
                     conversation_id: conversation.id,
                     reason_category: normalize_reason_category(reason_category)
                   })

    # Use existing handoff mechanism from ResponseBuilderJob
    handoff_result = trigger_handoff(tool_context, conversation, reason_category, reason)
    failure_message = handoff_failure_message(handoff_result)
    return failure_result(failure_message, tool_context.state) if failure_message

    tool_context.state[Captain::Assistant::SessionCaptureService::HANDOFF_REASON_STATE_KEY] = reason_category
    capture_business_handoff(conversation, tool_context, **business_details)
    "Conversation handed off to human support team#{" (Reason: #{reason})" if reason}"
  rescue StandardError => e
    ChatwootExceptionTracker.new(e).capture_exception
    failure_result('Failed to handoff conversation', tool_context.state)
  end

  private

  def capture_business_handoff(conversation, tool_context, business_lead_type: nil, business_lead_summary: nil, business_lead_fields_json: nil)
    return if tool_context.state&.dig(:source) == 'playground' || business_lead_type.blank? || business_lead_summary.blank?

    Captain::Leads::HandoffCaptureService.new(conversation, @assistant).stage!(
      lead_type: business_lead_type, summary: business_lead_summary, fields: JSON.parse(business_lead_fields_json.presence || '{}')
    )
  rescue StandardError => e
    # Capturing a lead must never block or misreport a completed live handoff.
    ChatwootExceptionTracker.new(e).capture_exception
  end

  def handoff_failure_message(result)
    case result
    when :already_active, :completed then nil
    when :stale then 'Handoff skipped because a newer customer message arrived'
    else 'Handoff skipped because the conversation changed'
    end
  end

  def accepted_handoff?(conversation)
    conversation.open? && conversation.ai_assignee.nil?
  end

  def trigger_handoff(tool_context, conversation, reason_category, reason)
    return trigger_legacy_handoff(tool_context, conversation, reason_category, reason) unless captain_v2_enabled?

    handoff_service = Captain::Conversation::HandoffService.new(conversation: conversation, assistant: @assistant, reason: reason)
    return handle_already_active_handoff(handoff_service, tool_context) if handoff_service.handoff_active?

    handoff_service.note_content
    note = nil
    handoff_result = conversation.with_lock do
      next :changed unless conversation.pending?
      next :stale if newer_customer_message_arrived?(tool_context.state)

      note = handoff_service.apply_extras!(lock: false)
      conversation.bot_handoff!(dispatch_event: false)
      raise ActiveRecord::Rollback unless accepted_handoff?(conversation)

      :completed
    end

    return handoff_result unless handoff_result == :completed

    finalize_tool_handoff(tool_context, conversation, reason_category, note)
    :completed
  end

  def handle_already_active_handoff(handoff_service, tool_context)
    triggering_message = find_triggering_message(tool_context.state, handoff_service.conversation)
    handoff_service.trigger_contact_capture_form!(triggering_message: triggering_message) unless tool_context.state[:lead_intake_needs_review]
    tool_context.state[:captain_v2_handoff_tool_completed] = true
    :already_active
  end

  def find_triggering_message(state, conversation)
    message_id = state&.dig(:responding_to_message_id)
    return conversation.messages.find_by(id: message_id) if message_id.present?

    conversation.messages.incoming.last
  end

  def rejection_for(tool_context, conversation, category, reason, business_details)
    rejection = handoff_rejection(tool_context, conversation, category)
    rejection || (NOT_NEEDED if needless?(tool_context, conversation, reason, business_details))
  end

  def handoff_rejection(tool_context, conversation, category)
    message = find_triggering_message(tool_context.state, conversation)
    return failure_result(ATTACHMENT_HANDOFF_ERROR, tool_context.state) if attachment_only_request?(message)
    return if tool_context.state[:priority_handoff]
    return unless category == 'customer_request' && @assistant.leads_enabled? && @assistant.required_lead_fields.any?

    CONTINUE_INTAKE unless Captain::Leads::CustomerHandoffRequest.new(@assistant, conversation).confirmed?(message)
  end

  # Decided once per run.
  def needless?(tool_context, conversation, reason, business_details)
    return false if always_needed?(tool_context, business_details)

    state = tool_context.state
    return state[:handoff_needless] if state.key?(:handoff_needless)

    message = find_triggering_message(state, conversation)
    state[:handoff_needless] = !Captain::Conversation::HandoffCheck.new(@assistant, conversation, message&.id).needed?(reason)
  end

  # The visitor's own request, a business inquiry, a failed lead and the steps of a scenario always get their person.
  def always_needed?(tool_context, business_details)
    state = tool_context.state
    return true if state[:priority_handoff] || state[:lead_intake_needs_review] || business_details.values.any?(&:present?)

    tool_context.try(:context).to_h[:current_agent].to_s.start_with?(Captain::Scenario::HANDOFF_KEY_PREFIX)
  end

  def attachment_only_request?(message)
    message&.incoming? && message.content.to_s.strip.blank? && message.attachments.exists?
  end

  def trigger_legacy_handoff(tool_context, conversation, reason_category, reason)
    handoff_service = Captain::Conversation::HandoffService.new(conversation: conversation, assistant: @assistant, reason: reason)
    return handle_already_active_handoff(handoff_service, tool_context) if handoff_service.handoff_active?

    note = handoff_service.apply_extras!(lock: false)
    record_handoff_note(tool_context, note) if note.present?
    conversation.bot_handoff!
    emit_tool_handoff_event(conversation, reason_category)
    send_out_of_office_message_if_applicable(conversation, tool_context)
    :completed
  end

  def finalize_tool_handoff(tool_context, conversation, reason_category, note)
    record_handoff_note(tool_context, note) if note.present?
    tool_context.state[:captain_v2_handoff_tool_completed] = true
    conversation.dispatch_bot_handoff_event
    emit_tool_handoff_event(conversation, reason_category)
    send_out_of_office_message_if_applicable(conversation, tool_context)
  end

  def emit_tool_handoff_event(conversation, reason_category)
    Captain::ConversationEvents.handed_off(conversation: conversation, assistant: @assistant,
                                           source: Captain::ConversationEvents::Sources::TOOL,
                                           reason_category: normalize_reason_category(reason_category),
                                           at: Time.current)
  end

  # Tool execution does not enforce the schema enum, and an unknown category
  # would fail the outcome's validated enum after the handoff already happened.
  # Record those handoffs as unclassified instead.
  def normalize_reason_category(reason_category)
    category = reason_category.to_s
    category if REASON_CATEGORIES.include?(category)
  end

  def record_handoff_note(tool_context, note)
    metadata = tool_context.state[:cw_metadata] ||= {}
    metadata[:handoff_note_id] = note.id
  end

  def send_out_of_office_message_if_applicable(conversation, tool_context)
    # Campaign conversations should never receive OOO templates — the campaign itself
    # serves as the initial outreach, and OOO would be confusing in that context.
    return if conversation.campaign.present?

    locale = tool_context.state[Captain::Conversation::CustomerLocale::STATE_KEY]
    ::MessageTemplates::Template::OutOfOffice.perform_if_applicable(conversation, locale: locale)
  end

  # TODO: Future enhancement - Add team assignment capability
  # This tool could be enhanced to:
  # 1. Accept team_id parameter for routing to specific teams
  # 2. Set conversation priority based on handoff reason
  # 3. Add metadata for intelligent agent assignment
  # 4. Support escalation levels (L1 -> L2 -> L3)
  #
  # Example future signature:
  # param :team_id, type: 'string', desc: 'ID of team to assign conversation to', required: false
  # param :priority, type: 'string', desc: 'Priority level (low/medium/high/urgent)', required: false
  # param :escalation_level, type: 'string', desc: 'Support level (L1/L2/L3)', required: false
end
