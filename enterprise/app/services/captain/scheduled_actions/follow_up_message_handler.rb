# Posts a scheduled follow-up in the chat: the template's text, or one the AI writes from the scenario's instructions.
class Captain::ScheduledActions::FollowUpMessageHandler
  ATTRIBUTE_VALUE = 'follow_up'.freeze

  def initialize(action)
    @action = action
    @conversation = action.conversation
    @assistant = action.assistant
  end

  def perform
    Captain::Conversation::AutomationGuard.proactive(@conversation, "scheduled_#{@action.id}") do
      latest = last_message_id
      text = content
      @conversation.reload.with_lock do
        next unless delivery_permitted?(text, latest)

        post(text)
      end
    end || :suppressed
  end

  private

  def delivery_permitted?(text, latest)
    return false if text.blank? || latest != last_message_id || Captain::Conversation::AutomationGuard.interrupted?

    policy = Captain::ReplyPolicy.new(@assistant.reload)
    policy.optional? && !policy.unsafe?(text) && !Captain::Leads::ContactPermission.new(@conversation).declined?
  end

  def last_message_id = @conversation.messages.where(private: false).maximum(:id)

  def post(text)
    @conversation.messages.create!(
      content: text, content_type: 'text', message_type: :outgoing, account_id: @conversation.account_id,
      inbox_id: @conversation.inbox_id, sender: @assistant, preserve_waiting_since: true,
      additional_attributes: { 'agent_name' => @assistant.agent_name, Captain::Conversation::CheckInState::ATTRIBUTE_KEY => ATTRIBUTE_VALUE }
    )
  end

  def content
    template = @action.payload['template']
    return Captain::EmailTemplates.new(@assistant).render(template, @conversation)[:body] if template.present?

    Captain::Conversation::CheckInService.new(conversation: @conversation, assistant: @assistant, brief: @action.payload['instructions']).perform
  end
end
