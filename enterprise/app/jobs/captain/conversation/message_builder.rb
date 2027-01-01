module Captain::Conversation::MessageBuilder
  private

  def collect_previous_messages
    @conversation.messages.where(message_type: [:incoming, :outgoing], private: false).flat_map do |message|
      message_hash = {
        content: prepare_multimodal_message_content(message),
        role: determine_role(message)
      }
      message_hash[:agent_name] = message.additional_attributes['agent_name'] if message.additional_attributes&.dig('agent_name').present?

      result = [message_hash]
      result << { role: 'user', content: message.selected_option_text } if message.selected_option_text.present?
      result
    end
  end

  def determine_role(message)
    message.message_type == 'incoming' ? 'user' : 'assistant'
  end

  def prepare_multimodal_message_content(message)
    Captain::OpenAiMessageBuilderService.new(message: message).generate_content
  end

  def create_messages(preserve_waiting_since: false, quiet: false)
    normalize_handoff_agent_name!
    return create_v1_message(preserve_waiting_since: preserve_waiting_since) unless captain_v2_enabled?

    payloads = reply_composer.messages(suppress_suggestions: waiting_for_human? || handoff_active_or_requested?, segment_kinds: true)
    payloads = enforce_delivery_policy(payloads)
    # Buttons-only bubbles may have no text; every text bubble must.
    payloads.each { |payload| validate_message_content!(payload[:content]) if payload[:content_type].in?([nil, 'text']) }
    payloads = stamp_widget_reply(payloads, quiet: quiet) if inbox.web_widget?
    answer, *cards = payloads
    primary_message = create_composed_message(answer, preserve_waiting_since: preserve_waiting_since)
    cards.each { |payload| create_composed_message(payload, preserve_waiting_since: preserve_waiting_since) }
    primary_message
  end

  def enforce_delivery_policy(payloads)
    policy = Captain::ReplyPolicy.new(@assistant.reload)
    captured = @run_result&.context&.dig(:state, :lead_summary_saved_this_run) == true
    return payloads unless payloads.any? { |item| policy.unsafe?(item.slice(:content, :content_attributes).to_json, captured: captured) }

    [{ content: @person_requested ? handoff_policy.handoff_message : policy.fallback(reply_locale), content_type: 'text' }]
  end

  # quiet: no follow-up, because this reply hands over or a form comes next. The replies after a handoff may have one: the
  # assistant still answers while the visitor waits.
  def stamp_widget_reply(payloads, quiet: false)
    responding_to = responding_to_customer_message
    early_welcome = Captain::Reply::EarlyWelcome.posted_after(@conversation, responding_to)
    payloads = Captain::Reply::Pacing.stamp(payloads, responding_to: responding_to, after: early_welcome)
    Captain::Reply::Attention.stamp(payloads, response: @response, assistant: @assistant,
                                              suppressed: quiet || (handoff_active_or_requested? && !waiting_for_human?))
  end

  def reply_composer
    Captain::Conversation::ReplyComposer.new(
      assistant: @assistant,
      conversation: @conversation,
      response: @response,
      run_result: @run_result,
      customer_message: responding_to_customer_message
    )
  end

  def create_v1_message(preserve_waiting_since: false)
    sanitizer = Captain::Conversation::ReplySanitizer.new(assistant: @assistant)
    content = sanitizer.sanitize_prose(@response['response'])
    validate_message_content!(content)
    create_outgoing_message(content, agent_name: @response['agent_name'], preserve_waiting_since: preserve_waiting_since)
  end

  def validate_message_content!(content)
    raise ArgumentError, 'Message content cannot be blank' if content.blank?
  end

  def create_outgoing_message(message_content, agent_name: nil, preserve_waiting_since: false)
    policy = Captain::ReplyPolicy.new(@assistant)
    message_content = policy.fallback(reply_locale) if policy.unsafe?(message_content)
    additional_attrs = agent_name.present? ? { agent_name: agent_name } : {}
    create_composed_message({ content: message_content, additional_attributes: additional_attrs }, preserve_waiting_since: preserve_waiting_since)
  end

  def create_composed_message(payload, preserve_waiting_since: false)
    progress = @response&.dig(Captain::Conversation::ScenarioProgress::KEY)
    if progress && payload.dig(:additional_attributes, :agent_name) == @response['agent_name']
      payload = payload.deep_merge(additional_attributes: { Captain::Conversation::ScenarioProgress::KEY => progress })
    end
    scenario = { Captain::Conversation::CheckInState::SCENARIO_KEY => replying_agent }
    payload = payload.deep_merge(additional_attributes: scenario) if scenario_lost?(payload)
    @conversation.messages.create!(
      payload.merge(
        message_type: :outgoing,
        account_id: account.id,
        inbox_id: inbox.id,
        sender: @assistant,
        preserve_waiting_since: preserve_waiting_since
      )
    )
  end

  def handoff_active_or_requested?
    v2_handoff_tool_fired? || v1_handoff_requested? || v2_handoff_tool_completed? || v2_handoff_declared?
  end

  def waiting_for_human?
    delegate_ownership_service.waiting?
  end

  def normalize_handoff_agent_name!
    return unless @response.is_a?(Hash) && (waiting_for_human? || handoff_active_or_requested?)

    @scenario_agent = @response['agent_name'] || @scenario_agent
    @response['agent_name'] = nil
  end

  # A handoff clears the agent name, and an order card has none. The steps of the scenario may still say when to write again.
  def scenario_lost?(payload)
    replying_agent.to_s.start_with?(Captain::Scenario::HANDOFF_KEY_PREFIX) && payload[:additional_attributes].to_h.symbolize_keys[:agent_name].blank?
  end

  def replying_agent = @scenario_agent || (@response['agent_name'] if @response.is_a?(Hash))
end
