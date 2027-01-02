# What already happened in this conversation, as facts for every reply prompt. Without them each turn reads like a first
# contact: the agent greets again, or repeats an answer the visitor did not get.
class Captain::Assistant::TurnSignals
  LONG_PAUSE = 30.minutes
  QUOTE_CHARS = 300

  def initialize(conversation:, history:, message:, responding_to_message_id: nil)
    @conversation = conversation
    @history = history
    @message = message
    @responding_to_message_id = responding_to_message_id
  end

  def to_h
    return {} if @history.none? { |entry| entry[:role].to_s == 'assistant' }

    { in_progress: true, repeated_message: repeated_message?, advice_failed: advice_failed?, pause: pause, replying_to: replying_to }.compact_blank
  end

  private

  # "yes" to one question and "yes" to the next are two answers, so short texts count only when they are a greeting.
  def repeated_message?
    return false unless @history.last[:role].to_s == 'assistant'

    current = normalize(@message)
    words = current.split
    return false if words.size <= 2 && (words.empty? || (words - Captain::Reply::Draft::GREETING_WORDS).any?)

    previous = @history.reverse_each.find { |entry| entry[:role].to_s == 'user' }
    previous.present? && normalize(previous[:content]) == current
  end

  def advice_failed?
    return false unless current_message

    Captain::Conversation::VisitorMeaning.of(current_message)['advice_failed'] == true
  end

  # "2 hours" when the visitor comes back after a break, nil in a running chat. A clicked button is answered on the
  # message that holds it, at the time of the click.
  def pause
    return unless current_message

    written_at = current_message.incoming? ? current_message.created_at : current_message.updated_at
    replied_at = public_messages.outgoing.where(created_at: ...written_at).maximum(:created_at)
    return unless replied_at && written_at - replied_at >= LONG_PAUSE

    ActionController::Base.helpers.distance_of_time_in_words(replied_at, written_at, locale: :en)
  end

  # The earlier message the visitor quoted with "Reply".
  def replying_to
    id = current_message.content_attributes.to_h['in_reply_to'] if current_message&.incoming?
    quoted = public_messages.find_by(id: id) if id
    return if quoted.nil? || quoted.deleted

    # The prompt puts it between double quotes, which the text itself must not close.
    Captain::Conversation::ShownContent.describe(quoted.content.to_s, quoted).squish.truncate(QUOTE_CHARS).tr('"“”', "'")
  end

  def current_message
    return unless @conversation

    @current_message ||= public_messages.find_by(id: @responding_to_message_id) || public_messages.incoming.reorder(id: :desc).first
  end

  def public_messages = @conversation.messages.where(private: false)

  def normalize(content)
    content = content.text if content.is_a?(RubyLLM::Content)
    content.to_s.downcase.scan(/[[:alnum:]]+/).join(' ')
  end
end
