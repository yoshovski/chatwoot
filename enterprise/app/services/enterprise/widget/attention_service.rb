module Enterprise::Widget::AttentionService
  INTENTS = { 'question' => 'awaiting_answer', 'check_in' => 'answer_complete' }.freeze

  # The follow-up the assistant wrote with its reply is posted as it is. A complete answer without one, or a contact form
  # left empty, gets a check-in written now, after the claim and outside the locks. Both reach the widget as messages, so there
  # is nothing to grant. A waiting question without a written follow-up only highlights the launcher.
  def perform(kind:, message_id: nil, event_id: nil)
    grant = super
    return grant if grant.nil? || grant[:kind] == 'sound'

    text = Captain::Reply::Nudge.text_of(@message)
    return grant if text.nil? && kind == 'question'

    text ? post_follow_up(kind, text) : post_check_in
    nil
  end

  private

  def post_check_in
    content = Captain::Conversation::AutomationGuard.proactive(@conversation, 'widget') { check_in_content }
    return if content.blank?

    post_follow_up('check_in', content[:text]) do |assistant|
      choices(assistant, content).take(Captain::ReplyPolicy.new(assistant).button_limit).map(&:stringify_keys).presence
    end
  end

  # The rules, the visitor or a colleague may have changed something since the reply was written.
  def post_follow_up(kind, text)
    @conversation.with_lock do
      next unless ::Conversation.uncached { still_eligible?(kind) }
      next if Captain::ReplyPolicy.new(@attention_assistant).unsafe?(text)

      follow_up = Captain::Conversation::WidgetFollowUp.new(@message, @attention_assistant)
      block_given? ? follow_up.post(text, choices: yield(@attention_assistant)) : follow_up.post(text)
    end
  end

  def still_eligible?(kind)
    @session.reload.active? && !@session.snoozed? && assistant_eligible?(kind) && unchanged_reply?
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

  # When the writer fails, the fixed line goes out instead. Only a reached spending limit keeps the assistant quiet.
  def check_in_content
    writer = Captain::Conversation::CheckInService.new(conversation: @conversation, assistant: @attention_assistant, widget: true)
    writer.payload
  rescue Captain::Conversation::AutomationGuard::LimitReached
    nil
  rescue StandardError => e
    Rails.logger.warn "[Widget][Attention] fixed check-in conversation=#{@conversation.id} error=#{e.class.name}"
    writer.default_payload
  end

  # Take a fresh snapshot on each side of the writer. Scope the reload to the
  # same visitor and inbox. Keep the claim transaction on the original instance.
  def attention_context
    ::Conversation.eager_load(account: %i[account_subscription account_signup], inbox: { captain_inbox: :captain_assistant })
                  .where(status: %i[pending open])
                  .find_by(id: @conversation.id, contact_inbox_id: @contact_inbox.id, contact_id: @conversation.contact_id,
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

    permission = Captain::Leads::ContactPermission.new(@conversation)
    return false if permission.declined? && speaks?(kind)
    return @conversation.messages.incoming.exists?(private: false) if kind == 'question'

    @visitor_text = permission.latest_visitor_text
    !@visitor_text.nil?
  end

  # Only a highlighted launcher, without any words, may follow a refusal.
  def speaks?(kind) = kind == 'check_in' || Captain::Reply::Nudge.text_of(@message).present?

  def attention_enabled?(assistant)
    assistant && @message.sender_id == assistant.id && assistant.account_id == @conversation.account_id &&
      @conversation.account.feature_enabled?('captain_integration_v2') && assistant.config['widget_attention_enabled'] != false
  end

  def attention_delay(assistant, kind)
    seconds = if kind == 'question'
                Captain::Behaviour.widget_check_in_awaiting_seconds(assistant)
              else
                Captain::Behaviour.widget_check_in_completed_seconds(assistant)
              end
    Captain::Reply::Nudge.delay_seconds(seconds, @message.additional_attributes[Captain::Reply::Nudge::KEY])
  end

  # Not while a human owns the conversation, a lead offer or form is due, or a follow-up is scheduled. An open conversation
  # belongs to the assistant only until a colleague answers.
  def assistant_may_follow_up?(assistant)
    ownership = Captain::Conversation::OwnershipService.new(conversation: @conversation, assistant: assistant)
    state = Captain::Conversation::CheckInState.new(conversation: @conversation, assistant: assistant)
    # Both the locked claim and the post-generation check already require this
    # assistant's outgoing message to be the latest public reply.
    ownership.may_reply? && !state.lead_guard? &&
      !Captain::Leads::FollowupFormService.new(assistant, @conversation).pending? &&
      !@conversation.captain_scheduled_actions.pending.exists?
  end
end
