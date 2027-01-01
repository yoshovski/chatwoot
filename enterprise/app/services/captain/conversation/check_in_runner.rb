# Sends one check-in per quiet period to pending conversations where the agent spoke last.
# Runs from the resolution job before auto-resolve, also when auto-resolve is off. All state comes from messages.
class Captain::Conversation::CheckInRunner
  MAX_FAILURES = 3

  def initialize(inbox:, assistant:)
    @inbox = inbox
    @assistant = assistant
  end

  # Returns the ids of the conversations that got a check-in in this run.
  def perform
    return [] unless @assistant.account.feature_enabled?('captain_integration_v2')

    candidates.filter_map { |conversation| conversation.id if check_in(conversation) == true }
  end

  def self.check_in_after(assistant) = Captain::Behaviour.check_in_after_minutes(assistant).minutes

  # Auto-resolve waits for a prospect's lead offer while the runner can still send it.
  def self.awaiting_lead_offer?(conversation, assistant)
    return false unless assistant.leads_enabled? && Captain::ReplyPolicy.new(assistant).optional?
    return false if Captain::Conversation::AutomationGuard.new(conversation).limited?
    return false if conversation.last_activity_at < Captain::Behaviour::CHECK_IN_LOOKBACK.ago
    return false if Captain::Conversation::AutomationGuard.settled?(conversation, 'check_in')

    state = Captain::Conversation::CheckInState.new(conversation: conversation, assistant: assistant)
    state.assistant_spoke_last? && state.lead_guard?
  end

  # True when something was sent, :silent when a business rule asks for silence: then it isn't tried again in this quiet period.
  # A failing check-in never stops the other conversations or the resolution that follows.
  # On the website the widget shows the generic check-in itself (Widget::AttentionService), so the sweep
  # only sends a deliberate lead offer there. A question still waiting for an answer is never repeated.
  def check_in(conversation)
    return false unless Captain::ReplyPolicy.new(@assistant).optional?

    Captain::Conversation::AutomationGuard.proactive(conversation, 'check_in') { generate_check_in(conversation) } || false
  end

  def generate_check_in(conversation)
    state = check_in_state(conversation)
    return false unless sweep_may_check_in?(conversation, state) && eligible?(conversation)

    # A prospect's first check-in is a lead offer; when follow-up isn't appropriate, a plain check-in marks the offer skipped.
    if state.lead_guard?
      offer = offer_lead(conversation)
      return :silent if offer == :silent
      return emitted(conversation, Captain::Conversation::CheckInState::LEAD_OFFER) if offer

      lead_offer_skipped = true
    end
    post_check_in(conversation, lead_offer_skipped: lead_offer_skipped)
  rescue ActiveRecord::RecordNotFound
    false
  rescue StandardError => e
    ChatwootExceptionTracker.new(e, account: conversation.account).capture_exception
    false
  end

  private

  def sweep_may_check_in?(conversation, state)
    return state.lead_guard? if conversation.inbox.web_widget?

    !state.awaiting_customer_answer?
  end

  def candidates
    now = Time.current
    @inbox.conversations.pending
          .where(last_activity_at: (now - Captain::Behaviour::CHECK_IN_LOOKBACK)...cutoff_time(now))
          .where.not(id: checked_in_conversation_ids)
          .reorder(last_activity_at: :asc)
          .limit(Limits::BULK_ACTIONS_LIMIT)
  end

  def cutoff_time(now = Time.current) = now - self.class.check_in_after(@assistant)

  # Conversations whose latest check-in came after the visitor's last message: this quiet period is covered.
  def checked_in_conversation_ids
    Message.outgoing.where(inbox_id: @inbox.id, sender: @assistant)
           .where('messages.additional_attributes ? :key', key: Captain::Conversation::CheckInState::ATTRIBUTE_KEY)
           .where.not('messages.additional_attributes @> ?', { Captain::Conversation::CheckInState::ATTRIBUTE_KEY =>
                                                                Captain::Conversation::CheckInState::WIDGET_FOLLOW_UP }.to_json)
           .where(created_at: Captain::Behaviour::CHECK_IN_LOOKBACK.ago..)
           .where.not('EXISTS (SELECT 1 FROM messages later WHERE later.conversation_id = messages.conversation_id ' \
                      'AND later.message_type = 0 AND later.id > messages.id)')
           .select(:conversation_id)
  end

  def offer_lead(conversation)
    service = Captain::Conversation::LeadOfferService.new(conversation: conversation, assistant: @assistant)
    proposal = service.proposal
    return proposal unless proposal.is_a?(Hash)

    post_locked(conversation) { service.deliver!(proposal) if check_in_state(conversation).lead_guard? }.present?
  end

  def post_check_in(conversation, lead_offer_skipped:)
    writer = Captain::Conversation::CheckInService.new(conversation: conversation, assistant: @assistant)
    payload = check_in_message_payload(writer, lead_offer_skipped: lead_offer_skipped)
    return writer.silenced? || failed_too_often?(conversation) ? :silent : false unless payload

    message = post_locked(conversation) do
      conversation.messages.create!(payload.merge(account_id: conversation.account_id, inbox_id: conversation.inbox_id,
                                                  sender: @assistant, preserve_waiting_since: true))
    end
    message ? emitted(conversation, Captain::Conversation::CheckInState::CHECK_IN) : false
  end

  # A failed call decided nothing about the rules, so later runs try again, a few times at most.
  def failed_too_often?(conversation)
    key = "captain:check_in_failures:#{conversation.id}:#{check_in_state(conversation).last_public_message.id}"
    failures = Redis::Alfred.incr(key)
    Redis::Alfred.expire(key, 1.day.to_i)
    failures >= MAX_FAILURES
  end

  def check_in_message_payload(service, lead_offer_skipped:)
    data = service.respond_to?(:payload) ? service.payload : { text: service.perform, suggested_replies: [] }
    return unless data

    attributes = check_in_attributes(lead_offer_skipped)
    content_type, content_attributes = check_in_type_and_attributes(data[:suggested_replies])

    { content: data[:text], content_type: content_type, content_attributes: content_attributes,
      message_type: :outgoing, additional_attributes: attributes }
  end

  def check_in_attributes(lead_offer_skipped)
    attributes = { 'agent_name' => @assistant.agent_name,
                   Captain::Conversation::CheckInState::ATTRIBUTE_KEY => Captain::Conversation::CheckInState::CHECK_IN }
    attributes[Captain::Conversation::CheckInState::LEAD_OFFER_SKIPPED_KEY] = true if lead_offer_skipped
    attributes
  end

  def check_in_type_and_attributes(raw_suggestions)
    return ['text', {}] unless @assistant.suggested_replies? && raw_suggestions.present?

    suggestions = Captain::Conversation::SuggestionFinalizer.new(
      assistant: @assistant, response: { 'suggested_replies' => raw_suggestions }, has_closing_question: false
    ).perform
    return ['text', {}] if suggestions.blank?

    ['input_select', { 'items' => suggestions, 'submit_value' => true }]
  end

  # Model calls happen outside the lock; inside it the conversation is reloaded and checked again,
  # so two overlapping runs send one check-in.
  def post_locked(conversation)
    conversation.with_lock do
      conversation.reload
      next unless eligible?(conversation) && Captain::ReplyPolicy.new(@assistant.reload).optional?

      guard = Captain::Conversation::AutomationGuard.current
      next if guard && (!guard.active? || guard.exhausted?)

      yield
    end
  end

  def eligible?(conversation)
    return false unless conversation.pending? && conversation.last_activity_at <= cutoff_time
    return false if Captain::Leads::ContactPermission.new(conversation).declined?

    state = check_in_state(conversation)
    return false unless state.assistant_spoke_last? && agent_may_reply?(conversation)
    return false if waiting_on_form?(conversation, state)

    !state.checked_in_this_quiet_period?
  end

  def waiting_on_form?(conversation, state)
    state.last_public_message.content_type == 'form' ||
      Captain::Leads::FollowupFormService.new(@assistant, conversation).pending?
  end

  def check_in_state(conversation) = Captain::Conversation::CheckInState.new(conversation: conversation, assistant: @assistant)

  def agent_may_reply?(conversation)
    ownership = Captain::Conversation::OwnershipService.new(conversation: conversation, assistant: @assistant)
    ownership.may_reply? && !ownership.waiting?
  end

  def emitted(conversation, kind)
    Captain::ConversationEvents.checked_in(conversation: conversation, assistant: @assistant, kind: kind, at: Time.current)
    true
  end
end
