module Captain::Assistant::AgentRunResponse
  private

  def validate_agent_result!(run_result)
    raise run_result.error if run_result.error
    return if run_result.output.is_a?(Hash)

    recovered = Captain::Assistant::DuplicateReply.recover(run_result.output, response_schema_for_runner)
    raise TypeError, 'Captain agent returned invalid structured output' unless recovered

    run_result.output = recovered
    Rails.logger.info '[Captain V2] Recovered duplicate structured reply'
  end

  def finalize_response(run_result, customer_message)
    enforce_reply_locale(run_result)
    record_turn_start(run_result)
    run_result = rewrite_oversized_response(run_result) if response_too_long?(run_result)
    raise "Captain response exceeds the channel limit of #{message_length_limit} characters" if response_too_long?(run_result)

    process_agent_result(run_result, customer_message)
  end

  def process_agent_result(run_result, customer_message)
    log_agent_result(run_result)
    structured_response = run_result.output.with_indifferent_access
    scenario_progress.apply!(structured_response, run_result.context) unless reply_suggestion?
    adopt_answer_locale(run_result, customer_message)
    state = run_result.context&.dig(:state)
    Captain::Reply::ClaimCheck.new(@assistant, @conversation).perform(structured_response, run_result, team_told: waiting_for_human?)
    policy = Captain::ReplyPolicy.new(@assistant)
    policy.enforce!(structured_response, state)
    normalize_parts!(structured_response)
    structured_response['handoff_tool_called'] = run_result.context&.dig(:captain_v2_handoff_tool_called) || false
    apply_lead_recovery_response(structured_response, run_result)
    structured_response['agent_name'] = resolved_agent_name(structured_response, run_result)
    policy.enforce!(structured_response, state)
  end

  def normalize_parts!(structured_response)
    response_parts = Captain::Assistant::ResponseParts.from_response(structured_response)
    structured_response['response_parts'] = response_parts.to_a
    structured_response['response'] = response_parts.plain_text
  end

  def resolved_agent_name(response, run_result)
    return nil if response['handoff_tool_called'] || response['handoff_requested']

    run_result.context&.dig(:current_agent)
  end

  def apply_lead_recovery_response(response, run_result)
    state = run_result.context&.dig(:state)
    message = state&.dig(:lead_capture_recovery_message)
    if message
      response.merge!('response_parts' => [{ 'text' => message, 'citation_indexes' => [] }], 'response' => message,
                      'suggested_replies' => [], 'lead_qualification_question' => false, 'follow_up' => nil,
                      'if_quiet' => { 'stay_silent' => true })
    end
    response.merge!('handoff_requested' => true, 'suggested_replies' => []) if state&.dig(:lead_failure_handoff)
  end

  # The reply text and tool results are customer data: keep them out of production (info) logs.
  def log_agent_result(run_result)
    Rails.logger.info "[Captain V2] Agent result: agent=#{run_result.context&.dig(:current_agent)} keys=#{run_result.output.keys.join(',')}"
  end

  def rewrite_oversized_response(run_result)
    response_parts = Captain::Assistant::ResponseParts.from_response(run_result.output)
    rendered_customer_message = customer_message_content(run_result)
    citation_markup_length = rendered_customer_message.length - response_parts.plain_text.length
    response_text_limit = message_length_limit - citation_markup_length
    raise 'Captain citation links exceed the channel limit' unless response_text_limit.positive?

    locale = run_result.context&.dig(:state, Captain::Conversation::CustomerLocale::STATE_KEY)
    response_rewriter.rewrite(run_result, response_parts: response_parts, response_text_limit: response_text_limit, **{ locale: locale }.compact)
  end

  def response_rewriter
    @response_rewriter ||= Captain::Assistant::ResponseRewriter.new(
      assistant: @assistant,
      attribute_provider: Captain::Assistant::InstrumentationAttributeProvider.new(self)
    )
  end

  def record_turn_start(run_result)
    history = Array(run_result.context&.dig(:conversation_history))
    turn_start_index = history.rindex { |message| message[:role].to_s == 'user' }
    run_result.context[:captain_v2_turn_start_index] = turn_start_index if turn_start_index
  end

  def response_too_long?(run_result)
    message_length_limit && customer_message_content(run_result).length > message_length_limit
  end

  def customer_message_content(run_result)
    response_parts = Captain::Assistant::ResponseParts.from_response(run_result.output)
    response_parts.customer_message_content(citation_urls: @assistant.trusted_citation_urls(run_result),
                                            citation_titles: @assistant.citation_titles(run_result),
                                            sources_format: Captain::Assistant::ResponseParts.sources_format(
                                              @conversation, sources_card: @assistant.citations_enabled?
                                            ))
  end

  def message_length_limit
    @message_length_limit ||= Captain::MessageLengthLimit.for(@conversation)
  end

  def error_response(error)
    {
      'response' => 'conversation_handoff',
      'response_parts' => [{ 'text' => 'conversation_handoff', 'citation_indexes' => [] }],
      'reasoning' => 'The assistant could not complete this request.',
      'error' => true,
      'error_reason' => error.class.name.underscore.tr('/', '_'),
      'handoff_tool_called' => @handoff_tool_called
    }
  end
end
