# Posts the follow-up for a visitor who stays on the page but does not answer. It is a message like any other, so the visitor
# keeps it, the team reads it and the assistant remembers it. It never sends an email: the visitor is looking at the page.
class Captain::Conversation::WidgetFollowUp
  def initialize(reply, assistant)
    @reply = reply
    @assistant = assistant
  end

  # New choices send their full question, like all buttons the assistant writes.
  def post(text, choices: nil)
    buttons = choices ? { items: choices, submit_value: true } : open_choices
    options = buttons[:items].present? ? { content_type: 'input_select', content_attributes: buttons } : { content_type: 'text' }
    @reply.conversation.messages.create!(
      content: text, message_type: :outgoing, sender: @assistant, account_id: @reply.account_id, inbox_id: @reply.inbox_id,
      preserve_waiting_since: true, additional_attributes: attributes(text), **options
    )
  end

  private

  # The buttons of the question move along: the widget shows them only under the latest message.
  def open_choices
    return {} unless @reply.input_select? && @reply.selected_option_text.blank?

    @reply.content_attributes.to_h.symbolize_keys.slice(:items, :submit_value)
  end

  def attributes(text)
    # Same agent and scenario step as the reply it belongs to, and no follow-up of its own.
    @reply.additional_attributes.slice('agent_name', Captain::Conversation::ScenarioProgress::KEY).merge(
      Captain::Conversation::CheckInState::ATTRIBUTE_KEY => Captain::Conversation::CheckInState::WIDGET_FOLLOW_UP,
      Captain::Reply::Pacing::REPLY_ID_KEY => SecureRandom.uuid, Captain::Reply::Pacing::OFFSET_KEY => typing_ms(text),
      'captain_reply_final' => true, Captain::Reply::Attention::INTENT_KEY => 'none'
    )
  end

  # The visitor sees it being typed. Not when it takes over buttons: until it shows, they could still click the old ones
  # and would then be asked again.
  def typing_ms(text) = open_choices.empty? ? Captain::Behaviour.bubble_pause_ms(text) : 0
end
