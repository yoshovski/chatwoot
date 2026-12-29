class Captain::Llm::ConversationFaqContentService
  def initialize(assistant, conversation)
    @assistant = assistant
    @conversation = conversation
  end

  def generate
    history = conversation_messages
    return unless history.any? { |turn| turn[:role] == 'support' }

    [
      'Business Context:',
      JSON.pretty_generate(business_context),
      "Conversation ID: ##{conversation.display_id}",
      "Channel: #{conversation.inbox.channel.name}",
      'Message History:',
      history.to_json
    ].join("\n")
  end

  private

  attr_reader :assistant, :conversation

  def conversation_messages
    messages = conversation
               .messages
               .where(message_type: %i[incoming outgoing], private: false)
               .order(created_at: :asc)

    messages.filter_map do |message|
      role = evidence_role(message)
      next unless role

      text = message.content_for_llm
      next if text.to_s.match?(/^(?:[- ]*forwarded message|begin forwarded message:|on .+ wrote:)/i)

      { role: role, text: text } if text.present?
    end
  end

  def evidence_role(message)
    return if message.deleted || message.content_attributes['forwarded'] == true
    return 'support' if human_support_reply?(message)

    'customer' if message.incoming? && message.sender_type == 'Contact'
  end

  def human_support_reply?(message)
    return false unless message.outgoing?
    return false if message.content_attributes['automation_rule_id'].present?
    return false if message.additional_attributes['campaign_id'].present?

    message.sender_type == 'User' || message.content_attributes['external_echo'].present?
  end

  def business_context
    {
      product_name: assistant.config['product_name'],
      assistant_description: assistant.description,
      instructions: assistant.config['instructions'],
      response_guidelines: assistant.response_guidelines,
      guardrails: assistant.guardrails
    }.compact
  end
end
