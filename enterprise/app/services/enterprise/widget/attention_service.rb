module Enterprise::Widget::AttentionService
  INTENTS = { 'question' => 'awaiting_answer', 'check_in' => 'answer_complete' }.freeze

  # The assistant writes the check-in for this conversation. It runs after the claim, outside the locks; when the model
  # fails the widget shows its fixed line and the reply's own buttons.
  def perform(kind:, message_id: nil, event_id: nil)
    grant = super
    return grant unless grant && grant[:kind] == 'check_in'

    content = Captain::Conversation::AutomationGuard.proactive(@conversation, 'widget') { check_in_content }
    return unless content && ::Conversation.uncached { still_eligible? }

    policy = Captain::ReplyPolicy.new(@attention_assistant)
    return if policy.unsafe?(content[:text])

    grant.merge(text: content[:text], suggestion_limit: policy.button_limit,
                suggestions: choices(@attention_assistant, content).take(policy.button_limit)).compact
  end

  private

  def still_eligible?
    @session.reload.active? && !@session.snoozed? && assistant_eligible?('check_in') && unchanged_reply?
  end

  def unchanged_reply?
    latest = @conversation.messages.where(private: false, message_type: [:incoming, :outgoing]).reorder(id: :desc).pick(:id, :updated_at)
    latest == [@message.id, @message.updated_at]
  end

  def choices(assistant, content)
    return [] if content[:suggested_replies].blank? || !assistant.suggested_replies?

    items = Captain::Conversation::SuggestionFinalizer.new(assistant: assistant, customer_message: @visitor_text,
                                                           response: { 'suggested_replies' => content[:suggested_replies] }).perform
    previous = previous_choices
    items.reject { |item| item.values.map(&:downcase).intersect?(previous) }.map(&:symbolize_keys)
  end

  def previous_choices
    Array(@message.content_attributes['items']).flat_map { |item| item.values_at('title', 'value') }.compact.map(&:downcase)
  end

  def check_in_content
    Captain::Conversation::CheckInService.new(conversation: @conversation, assistant: @attention_assistant, widget: true).generated || {}
  rescue Captain::Conversation::AutomationGuard::LimitReached
    nil
  rescue StandardError => e
    Rails.logger.warn "[Widget][Attention] check-in text fallback conversation=#{@conversation.id} error=#{e.class.name}"
    {}
  end

  # Take a fresh snapshot on each side of the writer. Scope the reload to the
  # same visitor and inbox. Keep the claim transaction on the original instance.
  def attention_context
    ::Conversation.eager_load(account: %i[account_subscription account_signup], inbox: { captain_inbox: :captain_assistant })
                  .pending.find_by(id: @conversation.id, contact_inbox_id: @contact_inbox.id, contact_id: @conversation.contact_id,
                                   inbox_id: @conversation.inbox_id, account_id: @conversation.account_id)
  end

  def assistant_eligible?(kind)
    return false unless @message.sender_type == 'Captain::Assistant'

    current = attention_context
    return false unless current

    @conversation = current
    assistant = @attention_assistant = assigned_assistant(current)
    return false unless attention_enabled?(assistant)
    return false unless permitted_attention?(assistant, kind)
    return false unless @message.additional_attributes['captain_attention_intent'] == INTENTS.fetch(kind)
    return false unless @message.created_at <= attention_delay(assistant, kind).seconds.ago

    assistant_may_follow_up?(assistant)
  end

  def assigned_assistant(current) = current.inbox.captain_inbox&.captain_assistant

  def permitted_attention?(assistant, kind)
    policy = Captain::ReplyPolicy.new(assistant)
    return false unless kind == 'question' ? policy.reminder? : policy.optional?
    return false if Captain::Conversation::AutomationGuard.new(@conversation).limited?
    return @conversation.messages.incoming.exists?(private: false) if kind == 'question'

    permission = Captain::Leads::ContactPermission.new(@conversation)
    return false if permission.declined?

    @visitor_text = permission.latest_visitor_text
    !@visitor_text.nil?
  end

  def attention_enabled?(assistant)
    assistant && @message.sender_id == assistant.id && assistant.account_id == @conversation.account_id &&
      @conversation.account.feature_enabled?('captain_integration_v2') && assistant.config['widget_attention_enabled'] != false
  end

  def attention_delay(assistant, kind)
    return Captain::Behaviour.widget_check_in_awaiting_seconds(assistant) if kind == 'question'

    Captain::Behaviour.widget_check_in_completed_seconds(assistant)
  end

  # Not while a human owns the conversation, a lead offer or form is due, or a follow-up is scheduled.
  def assistant_may_follow_up?(assistant)
    ownership = Captain::Conversation::OwnershipService.new(conversation: @conversation, assistant: assistant)
    state = Captain::Conversation::CheckInState.new(conversation: @conversation, assistant: assistant)
    # Both the locked claim and the post-generation check already require this
    # assistant's outgoing message to be the latest public reply in a pending chat.
    ownership.may_reply? && !state.lead_guard? &&
      !Captain::Leads::FollowupFormService.new(assistant, @conversation).pending? &&
      !@conversation.captain_scheduled_actions.pending.exists?
  end
end
