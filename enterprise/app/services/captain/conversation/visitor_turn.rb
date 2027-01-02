# The messages of the visitor that one turn answers, next to what the assistant wrote before them.
class Captain::Conversation::VisitorTurn
  # Messages sent shortly after each other belong together: "let me talk to a human" and then "hello?".
  TOGETHER = 10.minutes
  ASSISTANT_CHARS = 1500
  EARLIER_MESSAGES = 3

  def initialize(conversation, message)
    @conversation = conversation
    @message = message
  end

  # A click is stored on our own message, which then is the question it answers.
  def visitor_text
    @visitor_text ||= (@message.incoming? ? unanswered.pluck(:content).compact.join("\n") : @message.selected_option_text).to_s
  end

  def assistant_text
    earlier = public_messages.outgoing.where(id: ..@message.id).reorder(id: :desc).limit(EARLIER_MESSAGES).pluck(:id, :content)
    since = public_messages.incoming.where(id: ...first_unanswered_id).maximum(:id).to_i
    earlier.select { |id, _content| id > since }.reverse.map(&:last).compact_blank.join("\n").last(ASSISTANT_CHARS)
  end

  private

  def unanswered
    last_reply = public_messages.outgoing.where(id: ...@message.id).maximum(:id).to_i
    public_messages.incoming.where(id: (last_reply + 1)..@message.id, created_at: (@message.created_at - TOGETHER)..).reorder(:id)
  end

  def first_unanswered_id = @message.incoming? ? unanswered.minimum(:id) : @message.id
  def public_messages = @conversation.messages.where(private: false)
end
