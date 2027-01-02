class Captain::Conversation::ResponseBuilderJob < ApplicationJob # rubocop:disable Metrics/ClassLength
  prepend Captain::Conversation::JobTracing
  include Captain::Conversation::V1ActionClassifier
  include Captain::Conversation::V1FalsePromiseHandler
  include Captain::Conversation::V2LifecycleEvents
  include Captain::Conversation::MessageBuilder
  include Captain::Conversation::ResponseLifecycleLogging

  MAX_MESSAGE_LENGTH = 10_000
  retry_on ActiveStorage::FileNotFoundError, attempts: 3, wait: 2.seconds
  retry_on Faraday::BadRequestError, attempts: 3, wait: 2.seconds

  def perform(conversation, assistant, responding_to_message_id = nil)
    prepare_turn(conversation, assistant, responding_to_message_id)
    @conversation.reload
    return log_non_pending unless may_reply?

    start_reply

    return generate_and_process_response unless captain_v2_enabled?

    return log_pre_generation_discard if newer_customer_message_arrived?

    return unless @assistant.account_id == @conversation.account_id

    run_guarded_turn
  rescue ActiveStorage::FileNotFoundError, Faraday::BadRequestError => e
    handle_error(e)
    raise e
  rescue StandardError => e
    handle_error(e)
  ensure
    toggle_typing(Events::Types::CONVERSATION_TYPING_OFF) if @assistant
    Current.executed_by = nil
  end

  private

  def prepare_turn(conversation, assistant, message_id)
    @conversation = conversation
    @account = conversation.account
    @inbox = conversation.inbox
    @assistant = assistant
    @responding_to_message_id = message_id if captain_v2_enabled?
  end

  def run_guarded_turn
    message = responding_to_customer_message
    return if @responding_to_message_id && !message&.incoming? && !submitted_captain_suggestion?(message)

    @guard = Captain::Conversation::AutomationGuard.new(@conversation)
    result = @guard.run(message&.id || job_id) { handle_current_turn(message) }
    self.class.set(wait: 2.seconds).perform_later(@conversation, @assistant, message&.id) if result == :busy
  end

  def submitted_captain_suggestion?(message)
    # The listener claims the visitor's selection on the original outgoing suggestion.
    message&.input_select? && message.sender_type == 'Captain::Assistant' &&
      message.content_attributes['captain_suggestion_handled'] == true && message.selected_option_text.present?
  end

  def handle_current_turn(message)
    return :stale if newer_customer_message_arrived? || !may_reply?

    reason = priority_reason(message)
    return answer_request_while_waiting if reason == 'customer_request' && assistant_explains_wait?(message)
    return priority_handoff(reason) if reason
    return pause_automation if @guard.limited?

    generate_response_with_v2
  end

  # Without a decision, at a spending limit or when no model answers, the word lists decide.
  def priority_reason(message)
    meaning = Captain::Conversation::VisitorMeaning.new(assistant: @assistant, conversation: @conversation, message: message)
    @meaning = meaning.decide unless @guard.limited?
    Captain::ReplyPolicy.new(@assistant).priority_reason(visitor_text(message), person: @meaning&.fetch('person'))
  end

  def visitor_text(message) = message&.selected_option_text.presence || message&.content

  # A colleague was asked already, so the assistant can say so in its own words. What a rule keeps from it, or a paused
  # assistant, still gets the fixed message: a request for a person never stays without an answer.
  def assistant_explains_wait?(message)
    delegate_ownership_service.waiting? && !@guard.limited? && !Captain::ReplyPolicy.new(@assistant).restricted?(visitor_text(message))
  end

  def answer_request_while_waiting
    # A failed first attempt already sent the fixed message.
    return if executions > 1

    @person_requested = true
    @reply_before_request = last_public_reply_id
    generate_response_with_v2
    confirm_unanswered_request if @guard.active?
  end

  # The answer failed, was empty, had to be withheld or went over the spending limit. A colleague may have taken over meanwhile.
  def confirm_unanswered_request
    @conversation.reload
    # The early welcome is no answer. Only the website has one; elsewhere the greeting is part of the answer.
    welcome = Captain::Reply::EarlyWelcome.posted_after(@conversation, responding_to_customer_message) if inbox.web_widget?
    return unless [@reply_before_request, welcome&.id].include?(last_public_reply_id)
    return if !may_reply? || newer_customer_message_arrived?

    confirm_requested_handoff(again: true)
  end

  def last_public_reply_id = @conversation.messages.outgoing.where(private: false).maximum(:id)

  def pause_automation
    return unless @guard.pause! && may_reply? && !newer_customer_message_arrived?
    # "You can ask for a human" is no answer to someone who just did.
    return if @person_requested

    locale = reply_locale || Captain::Conversation::CustomerLocale.resolve(conversation: @conversation, assistant: @assistant)
    text = Captain::Conversation::CustomerLocale.translate('conversations.captain.automation_paused',
                                                           locale: locale, assistant: @assistant)
    create_outgoing_message(text)
  end

  def start_reply
    Rails.logger.info "[Captain][ResponseBuilder] queue_ms=#{((Time.current - enqueued_at) * 1000).round}" if enqueued_at
    Current.executed_by = @assistant
    toggle_typing(Events::Types::CONVERSATION_TYPING_ON)
  end

  # Shows "typing" in the widget and the dashboard while Captain works, also when it
  # keeps answering after a handoff.
  def toggle_typing(event)
    Conversations::TypingStatusManager.new(@conversation, @assistant, {}).trigger_typing_event(event, false)
  end

  def delegate_ownership_service
    Captain::Conversation::OwnershipService.new(
      conversation: @conversation,
      assistant: @assistant
    )
  end

  def may_reply?
    delegate_ownership_service.may_reply?
  end

  def account
    @account || @conversation.account
  end

  def inbox
    @inbox || @conversation.inbox
  end

  def generate_and_process_response
    message_history = collect_previous_messages
    @response = Captain::Llm::AssistantChatService.new(assistant: @assistant, conversation: @conversation).generate_response(
      message_history: message_history
    )
    classify_v1_response_action(message_history) if may_reply?
    repair_v1_false_promise_response(message_history) if may_reply?
    process_response
  end

  # Explicit requests bypass all model calls, including the handoff summary and lead classifier.
  def priority_handoff(reason)
    return if newer_customer_message_arrived?
    return confirm_requested_handoff(again: true) if delegate_ownership_service.waiting?
    return create_outgoing_message(handoff_policy.keep_message) if handoff_policy.keep?

    state = { conversation: { id: @conversation.id }, priority_handoff: true, responding_to_message_id: @responding_to_message_id }
    state[Captain::Conversation::CustomerLocale::STATE_KEY] = visitor_locale
    context = Agents::ToolContext.new(run_context: Agents::RunContext.new({ state: state }))
    Captain::Tools::HandoffTool.new(@assistant).perform(context, reason_category: reason, reason: reason.humanize)
    acknowledge_priority_handoff(context.state[:captain_v2_handoff_tool_completed])
  end

  def acknowledge_priority_handoff(completed)
    @conversation.reload
    return if !@guard.active? || newer_customer_message_arrived? || delegate_ownership_service.human_taken_over?

    if completed && @conversation.open?
      confirm_requested_handoff
    elsif conversation_pending?
      create_outgoing_message(handoff_policy.keep_message)
    end
  end

  # again: a colleague is awaited already, so the form comes back only within its limits and not after a refusal.
  def confirm_requested_handoff(again: false)
    Captain::Conversation::CustomerLocale.record(@conversation, @responding_to_message_id, visitor_locale)
    create_handoff_message(preserve_waiting_since: true)
    # On the website nobody can answer a visitor who leaves without an address. An open lead form asks for it already.
    return if !inbox.web_widget? || Captain::Leads::FollowupFormService.new(@assistant, @conversation).pending?
    return trigger_handoff_contact_form(follow_up: true) unless again

    contact_capture_service.show_form_again!(triggering_message: responding_to_customer_message, locale: visitor_locale, follow_up: true)
  end

  def generate_response_with_v2
    runner_service = v2_runner_service
    include_ids = Captain::Assistant::TieredRoutingHelper.mode_for(@assistant.account_id).in?(%w[shadow on])
    builder = Captain::Conversation::MessageHistoryBuilderService.new(conversation: @conversation)
    message_history = builder.perform(include_message_ids: include_ids)
    @response = runner_service.generate_response(message_history: message_history)
    @run_result = runner_service.last_run_result

    @v2_handoff_tool_completed = runner_service.handoff_completed?
    @v2_response_discarded = runner_service.response_discarded?
    return unless @guard.active?
    return pause_automation if @guard.exhausted? && !v2_handoff_tool_completed?

    deliver_v2_response
  end

  def deliver_v2_response
    completed_handoff = v2_handoff_tool_completed?
    return if !completed_handoff && (@v2_response_discarded || newer_customer_message_arrived?)

    Captain::Conversation::CustomerLocale.record(@conversation, @responding_to_message_id, reply_locale) unless @v2_response_discarded
    return if !completed_handoff && reply_withheld?

    decide_silence
    process_response
  end

  # Whether nothing may follow this reply depends on what the visitor said and on the rules of the business, not on the model that wrote
  # the reply: a small one likes to stay silent. It counts only for rules that it alone has read, those of its scenario or very long
  # ones. A lead that could not be saved keeps its silence.
  def decide_silence
    return unless @meaning && @response.is_a?(Hash)
    return if @run_result&.context&.dig(:state, :lead_capture_recovery_message)

    @response['if_quiet'] = @response['if_quiet'].to_h.merge('stay_silent' => silence_due?)
  end

  def silence_due?
    return true if @meaning['done'] || @meaning['quiet_rule']

    (scenario_reply? || !@meaning.key?('quiet_rule')) && Captain::Reply::Nudge.silent?(@response)
  end

  # A request for a person gets the fixed message about the colleague, not "Could you try asking that another way?" or the
  # message for an empty answer.
  def reply_withheld?
    reply_language_unavailable? || (@person_requested && (@response['reply_replaced'] || handoff_detector.empty_response?))
  end

  def reply_language_unavailable?
    @run_result&.context&.dig(:state, :reply_language_unavailable)
  end

  def reply_locale
    @run_result&.context&.dig(:state, Captain::Conversation::CustomerLocale::STATE_KEY)
  end

  # Without a run, for example when the visitor asks for a person, the message they just wrote decides.
  def visitor_locale
    reply_locale || Captain::Conversation::CustomerLocale.resolve(conversation: @conversation, assistant: @assistant,
                                                                  customer_message: responding_to_customer_message)
  end

  def v2_runner_service
    run_options = Captain::Assistant::AgentRunnerService::RunOptions.new(
      responding_to_message_id: @responding_to_message_id
    )
    Captain::Assistant::AgentRunnerService.new(assistant: @assistant, conversation: @conversation, run_options: run_options)
  end

  def process_response # rubocop:disable Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
    # The V2 runner rescues its own generation errors and signals them via an error
    # response instead of raising, so the failure event must be emitted here — the
    # top-level handle_error path only sees exceptions raised outside the runner.
    record_v2_response_failure(@response['error_reason']) if v2_generation_errored?

    if handoff_kept?
      process_kept_handoff
    elsif v2_handoff_tool_fired?
      process_v2_handoff_response
    elsif v1_handoff_requested?
      delegate_ownership_service.waiting? ? process_v1_handoff_while_waiting : process_v1_handoff_request
    elsif v2_handoff_declared?
      process_v2_declared_handoff
    elsif v2_handoff_safety_net_triggered?
      process_v2_declared_handoff(source: Captain::ConversationEvents::Sources::SAFETY_NET)
    elsif v2_empty_response_handoff?
      process_v2_empty_response_handoff
    elsif may_reply?
      process_standard_response
    end
  end

  # The assistant's settings say to keep the conversation instead of handing off right now, so a
  # handoff signal from the answer, the safety net or an empty answer only gets a reply.
  def handoff_kept?
    return false unless conversation_pending? && handoff_policy.keep?

    v1_handoff_requested? || v2_handoff_declared? || v2_handoff_safety_net_triggered? || v2_empty_response_handoff?
  end

  def process_kept_handoff
    return process_standard_response if kept_answer_deliverable?

    message = create_outgoing_message(handoff_policy.keep_message)
    capture_assistant_session(result_message: message, credits_consumed: 0.0)
  end

  def kept_answer_deliverable?
    return false if @response['error'] || legacy_v1_handoff_token? || v2_handoff_declared?

    Captain::Assistant::ResponseParts.from_response(@response).plain_text.present?
  end

  def handoff_policy
    @handoff_policy ||= Captain::Conversation::HandoffPolicy.new(assistant: @assistant, conversation: @conversation, locale: visitor_locale)
  end

  def process_v1_handoff_while_waiting
    # Gets the fixed message with the form below it instead.
    return if @person_requested && legacy_v1_handoff_token?

    trigger_handoff_contact_form
    # The handoff token (also what a failed V2 run returns) is internal. The
    # conversation is already waiting for a human, so post nothing for it.
    return if legacy_v1_handoff_token?

    process_standard_response
  end

  def process_v1_handoff_request
    # V1 only signals via the response string — no state has been touched yet. If
    # the conversation isn't pending anymore, a human took over mid-run; bail out
    # rather than posting a stale handoff message on top of their reply.
    return unless conversation_pending?

    process_v1_handoff
    record_v2_failure_handoff(source: Captain::ConversationEvents::Sources::GENERATION_FAILURE) if v2_generation_errored?
  end

  def process_standard_response
    @conversation.reload
    return unless may_reply?

    message = nil
    ActiveRecord::Base.transaction do
      next if captain_v2_enabled? && newer_customer_message_arrived?

      preserve_waiting = delegate_ownership_service.waiting?
      form_next = contact_form_next?
      message = create_messages(preserve_waiting_since: preserve_waiting, quiet: form_next)
      show_contact_form_again if form_next
      Rails.logger.info("[CAPTAIN][ResponseBuilderJob] Incrementing response usage for #{account.id}")
      account.increment_response_usage
    end
    return unless message

    log_reply_time
    delegate_ownership_service.clear_returned_to_ai_flag!
    capture_assistant_session(result_message: message, credits_consumed: 1.0)
    record_v2_response_completed(message) if captain_v2_enabled?
    apply_v2_reply_labels(handed_off: false, answer: message.content)
  end

  # How long the visitor waited for this reply. A clicked button changes its message, a typed text is a new one.
  def log_reply_time
    asked = @conversation.messages.find_by(id: @responding_to_message_id)
    return unless asked

    waited = Time.current - (asked.incoming? ? asked.created_at : asked.updated_at)
    Rails.logger.info "[Captain][ReplyTime] conversation_id=#{@conversation.id} reply_ms=#{(waited * 1000).round}"
  end

  def process_v2_handoff_response
    # Captain V1 infers completion from status. Captain V2 uses the completion
    # marker set inside the locked handoff.
    if captain_v2_enabled?
      return unless v2_handoff_response_deliverable?

      v2_handoff_tool_completed? ? process_v2_handoff : process_v1_handoff
      record_v2_failure_handoff(source: Captain::ConversationEvents::Sources::TOOL) unless v2_handoff_tool_completed?
    else
      conversation_pending? ? process_v1_handoff : process_v2_handoff
    end

    capture_assistant_session(result_message: @handoff_message, credits_consumed: 0.0)
  end

  def v1_handoff_requested?
    legacy_v1_handoff_token? || classifier_v1_handoff_requested?
  end

  def classifier_v1_handoff_requested?
    @response['action'] == 'handoff'
  end

  def legacy_v1_handoff_token?
    @response['response'] == 'conversation_handoff'
  end

  def v2_handoff_tool_fired? = Captain::Conversation::HandoffDetector.tool_fired?(@response)
  def v2_handoff_tool_completed? = @v2_handoff_tool_completed == true
  def v2_handoff_declared? = Captain::Conversation::HandoffDetector.declared?(@response)
  def v2_handoff_response_deliverable? = v2_handoff_tool_completed? || conversation_pending? || delegate_ownership_service.waiting?

  def process_v1_handoff
    I18n.with_locale(@assistant.account.locale) do
      Rails.logger.info(
        "[CAPTAIN][ResponseBuilderJob] V1 handoff requested for account=#{account.id} conversation=#{@conversation.display_id} " \
        "source=#{@response&.dig('action_source') || 'legacy'} reason=#{@response&.dig('action_reason')}"
      )
      apply_handoff_extras
      @conversation.waiting_since = Time.current
      @conversation.bot_handoff!
      return report_v1_handoff_not_executed if conversation_pending?

      create_handoff_message(preserve_waiting_since: true)
      send_out_of_office_message_if_applicable
      trigger_handoff_contact_form
      apply_v2_reply_labels(handed_off: true, answer: @handoff_message&.content) if captain_v2_enabled?
    end
  end

  def process_v2_handoff
    # HandoffTool already ran bot_handoff! + OOO inside the agent loop. Preserve
    # waiting_since so this message doesn't clear the timestamp it left in place.
    I18n.with_locale(@assistant.account.locale) do
      answer = create_messages(preserve_waiting_since: true, quiet: true) if deliverable_v2_handoff_answer?
      # A delivered answer already tells the customer a colleague will continue.
      @handoff_message = answer || create_handoff_message(preserve_waiting_since: true)
      ensure_handoff_note_ordering(@handoff_message) if @handoff_message
      trigger_handoff_contact_form
      apply_v2_reply_labels(handed_off: true, answer: @handoff_message&.content)
    end
  end

  def ensure_handoff_note_ordering(outgoing_message)
    return if outgoing_message.blank?

    note = find_handoff_private_note
    return if note.blank? || !note.private?
    return unless note.created_at <= outgoing_message.created_at

    note.update!(created_at: outgoing_message.created_at + 1.second)
  end

  # HandoffTool records the note it posted. With the agent's handoff note turned off there is none, and another
  # private note (a scenario's add_private_note) must not be moved.
  def find_handoff_private_note
    note_id = @run_result&.context&.dig(:state, :cw_metadata, :handoff_note_id)
    @conversation.messages.find_by(id: note_id) if note_id
  end

  def handoff_reply(custom_message)
    return create_outgoing_message(custom_message, preserve_waiting_since: true) if custom_message.present?

    create_messages(preserve_waiting_since: true, quiet: true)
  end

  # When a pending conversation has a declared transfer but no completed tool
  # receipt, confirm the handoff before acknowledging it to the visitor.
  def process_v2_declared_handoff(source: Captain::ConversationEvents::Sources::DECLARED, custom_message: nil)
    return process_standard_response unless conversation_pending?

    I18n.with_locale(@assistant.account.locale) do
      Rails.logger.info(
        "[CAPTAIN][ResponseBuilderJob] Handoff #{source} without the handoff tool for account=#{account.id} " \
        "conversation=#{@conversation.display_id}"
      )
      apply_handoff_extras
      @conversation.bot_handoff!
      return report_v1_handoff_not_executed if conversation_pending?

      @handoff_message = handoff_reply(custom_message)
      record_v2_declared_handoff(source: source)
      send_out_of_office_message_if_applicable
      # A custom message says that the assistant had no answer.
      trigger_handoff_contact_form(follow_up: custom_message.blank? && form_follow_up)
      apply_v2_reply_labels(handed_off: true, answer: @handoff_message&.content)
    end

    capture_assistant_session(result_message: @handoff_message, credits_consumed: 0.0)
  end

  def v2_empty_response_handoff?
    return false unless captain_v2_enabled?
    return false unless conversation_pending?

    handoff_detector.empty_response?
  end

  def handoff_detector
    Captain::Conversation::HandoffDetector.new(
      assistant: @assistant, response: @response, customer_message: responding_to_customer_message, composer: reply_composer
    )
  end

  def process_v2_empty_response_handoff
    handoff_text = Captain::Conversation::CustomerLocale.translate(
      'conversations.captain.empty_response_handoff', locale: reply_locale || @assistant.account.locale, assistant: @assistant
    )
    process_v2_declared_handoff(custom_message: handoff_text)
  end

  def apply_v2_reply_labels(handed_off: false, answer: nil)
    return unless captain_v2_enabled? && @assistant.reply_labels?

    labels = Captain::Conversation::ReplyLabels.new(
      assistant: @assistant,
      customer_message: responding_to_customer_message,
      answer: v2_reply_answer_text(answer),
      products_shown: v2_products_shown?,
      handed_off: handed_off
    ).labels

    return if labels.empty?

    labels.each { |title| account.labels.find_or_create_by!(title: title) }
    @conversation.add_labels(labels)
  end

  def v2_reply_answer_text(answer)
    answer.presence || @handoff_message&.content.presence || Captain::Assistant::ResponseParts.from_response(@response).plain_text
  end

  def v2_products_shown?
    @assistant.shopify_catalog_tools_available? &&
      Captain::Conversation::ProductCardsBuilder.new(
        assistant: @assistant,
        conversation: @conversation,
        response: @response,
        run_result: @run_result
      ).products?
  end

  def v2_handoff_safety_net_triggered?
    return false unless captain_v2_enabled?
    return false unless @assistant.handoff_safety_net?
    return false unless conversation_pending?

    handoff_detector.safety_net_triggered?
  end

  def deliverable_v2_handoff_answer?
    return false if @v2_response_discarded || @response['error'] || legacy_v1_handoff_token? || newer_customer_message_arrived?

    @conversation.reload
    @conversation.open? && !delegate_ownership_service.human_taken_over? &&
      Captain::Assistant::ResponseParts.from_response(@response).plain_text.present?
  end

  def send_out_of_office_message_if_applicable
    # Campaign conversations should never receive OOO templates — the campaign itself
    # serves as the initial outreach, and OOO would be confusing in that context.
    return if @conversation.campaign.present?

    ::MessageTemplates::Template::OutOfOffice.perform_if_applicable(@conversation, locale: reply_locale)
  end

  def create_handoff_message(preserve_waiting_since: false)
    @handoff_message = create_outgoing_message(handoff_policy.handoff_message, preserve_waiting_since: preserve_waiting_since)
  end

  # Capture runs outside the delivery transaction and never raises (the service
  # swallows its own failures): a session-logging bug must never roll back the
  # customer reply or trigger the top-level handle_error handoff on top of it.
  def capture_assistant_session(result_message:, credits_consumed:)
    Captain::Assistant::SessionCaptureService.new(assistant: @assistant, conversation: @conversation, run_result: @run_result,
                                                  result_message: result_message, credits_consumed: credits_consumed).capture
  end

  def handle_error(error)
    log_error(error)
    @response ||= {}
    @response['action_source'] ||= 'error'
    @response['action_reason'] ||= error_action_reason(error)
    record_v2_response_failure(error_action_reason(error)) if captain_v2_enabled?
    process_error_handoff
    true
  end

  def stale_failure?
    @guard&.exhausted? || (captain_v2_enabled? && newer_customer_message_arrived?)
  end

  def process_error_handoff
    return confirm_unanswered_request if @person_requested
    return unless conversation_pending? && !handoff_policy.keep?
    return if stale_failure?

    process_v1_handoff
    record_v2_failure_handoff(source: Captain::ConversationEvents::Sources::GENERATION_FAILURE) if captain_v2_enabled?
  end

  def log_error(error)
    ChatwootExceptionTracker.new(error, account: account).capture_exception
  end

  def error_action_reason(error)
    error.class.name.underscore.tr('/', '_')
  end

  def captain_v2_enabled?
    account.feature_enabled?('captain_integration_v2')
  end

  def report_v1_handoff_not_executed
    error = StandardError.new("Captain V1 handoff requested but conversation #{@conversation.display_id} is still pending")
    ChatwootExceptionTracker.new(error, account: account).capture_exception
    Rails.logger.error(
      "[CAPTAIN][ResponseBuilderJob] V1 handoff requested but not executed for account=#{account.id} " \
      "conversation=#{@conversation.display_id}"
    )
  end

  def newer_customer_message_arrived?
    return false if @responding_to_message_id.blank?

    Conversation.uncached do
      @conversation.messages
                   .captain_response_triggering
                   .exists?(['messages.id > ?', @responding_to_message_id])
    end
  end

  def apply_handoff_extras
    Captain::Conversation::HandoffService.new(
      conversation: @conversation,
      assistant: @assistant
    ).apply_extras!
  end

  def trigger_handoff_contact_form(follow_up: form_follow_up)
    return if @run_result&.context&.dig(:state, :lead_intake_needs_review)

    Captain::Conversation::HandoffService.new(
      conversation: @conversation,
      assistant: @assistant
    ).trigger_contact_capture_form!(triggering_message: responding_to_customer_message, locale: reply_locale, follow_up: follow_up)
  end

  # A visitor who leaves the form empty hears from the assistant once more, unless it said goodbye or could not answer at all.
  def form_follow_up
    return false if legacy_v1_handoff_token? || @response['error'] || @response['action_source'] == 'error'

    !Captain::Reply::Nudge.silent?(@response) && (Captain::Reply::Nudge.wait_of(@response) || true)
  end

  # The model asks for the form, or promises a colleague although one is awaited already. "Could you try asking that another
  # way?" stands for a reply that was not sent, and promises nothing.
  def contact_form_next?
    return false if @response['reply_replaced']
    return false unless captain_v2_enabled? && inbox.web_widget? && waiting_for_human?
    return false unless @response['show_contact_form'] == true || v2_handoff_declared?

    contact_capture_service.may_show_form_again?
  end

  def show_contact_form_again
    contact_capture_service.show_form_again!(triggering_message: responding_to_customer_message, locale: reply_locale,
                                             follow_up: form_follow_up)
  end

  def contact_capture_service
    Captain::Conversation::ContactCaptureService.new(conversation: @conversation, assistant: @assistant)
  end

  def responding_to_customer_message
    return @conversation.messages.where(id: @responding_to_message_id).first if @responding_to_message_id.present?

    @conversation.messages.incoming.last
  end
end
