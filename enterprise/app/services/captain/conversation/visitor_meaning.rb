# What the visitor means by the messages this turn answers: asks for a person, refuses to be contacted, or is done. Decided once per turn
# and kept on the message, because a refusal counts for the rest of the chat.
class Captain::Conversation::VisitorMeaning
  KEY = 'captain_meaning'.freeze
  MAX_CHARS = 1500
  EARLIER_MESSAGES = 3
  Question = Captain::Assistant::DecisionModel::Question

  QUESTIONS = {
    person: Question.new(
      ask: 'Does the visitor ask in `visitor_message` to talk to or be helped by a human from the business instead of the bot?',
      yes: 'Any request, direct or indirect and in any language, for a person, an employee or someone real',
      no: 'Anything else, also a message that only mentions people, agents, staff or a call'
    ),
    refusal: Question.new(
      ask: 'Reading `visitor_message` as the answer to `assistant_message`: does the visitor refuse to be contacted outside this chat, by ' \
           'email, phone or message?',
      yes: 'Turns down an offer to email, call or write, or says they do not want to be contacted that way',
      no: 'Anything else, such as no thanks to more help, turning down a product or option, or reporting a missing email'
    ),
    done: Question.new(
      ask: 'Is `visitor_message`, read as the answer to `assistant_message`, the end of this chat for the visitor?',
      yes: 'Does nothing but say thanks or goodbye, turns down more help, or shows that the visitor is upset',
      no: 'Asks or tells something, answers a question of the assistant, or says thanks and goes on'
    )
  }.freeze
  QUIET_RULE = Question.new(
    ask: 'Does one of the `business_rules` say that the business does not write again by itself to a visitor who went quiet?',
    yes: "Forbids a message to a visitor who does not answer, or asks to wait longer than #{Captain::Reply::Nudge::LONGER_MIN_SECONDS} seconds " \
         'before one',
    no: 'No rule is about visitors who do not answer, or it only asks for a shorter wait or for a certain wording'
  )

  def self.refusal(additional_attributes) = additional_attributes.to_h.dig(KEY, 'refusal')

  def initialize(assistant:, conversation:, message:)
    @assistant = assistant
    @conversation = conversation
    @message = message
  end

  # { 'person' =>, 'refusal' =>, 'done' =>, 'quiet_rule' => } or nil. quiet_rule only when the business has rules.
  def decide
    return if @message.nil? || visitor_text.blank?

    stored || store(Captain::Assistant::DecisionModel.new(@assistant).decide('visitor_meaning', questions, state))
  end

  private

  def questions = rules.any? ? QUESTIONS.merge(quiet_rule: QUIET_RULE) : QUESTIONS
  def rules = @rules ||= Captain::Conversation::CheckInState.new(conversation: @conversation, assistant: @assistant).business_rules

  def state
    { assistant_message: assistant_text, visitor_message: visitor_text,
      business_rules: (rules.join("\n").truncate(MAX_CHARS * 2) if rules.any?) }.compact
  end

  # A click is stored on our own message, which then is the question it answers.
  def visitor_text
    @visitor_text ||= (@message.incoming? ? unanswered.pluck(:content).compact.join("\n") : @message.selected_option_text).to_s.last(MAX_CHARS)
  end

  def assistant_text
    earlier = public_messages.outgoing.where(id: ..@message.id).reorder(id: :desc).limit(EARLIER_MESSAGES).pluck(:id, :content)
    since = public_messages.incoming.where(id: ...first_unanswered_id).maximum(:id).to_i
    earlier.select { |id, _content| id > since }.reverse.map(&:last).compact_blank.join("\n").last(MAX_CHARS)
  end

  # Several messages in a row belong together: "let me talk to a human" and then "hello?".
  def unanswered
    last_reply = public_messages.outgoing.where(id: ...@message.id).maximum(:id).to_i
    public_messages.incoming.where(id: (last_reply + 1)..@message.id).reorder(:id)
  end

  def first_unanswered_id = @message.incoming? ? unanswered.minimum(:id) : @message.id
  def public_messages = @conversation.messages.where(private: false)
  def stored = (@message.additional_attributes.to_h[KEY] if @message.incoming?)

  # Written for every message, so without the events that automation rules and webhooks listen to.
  def store(decision)
    decision = decision&.stringify_keys
    return decision unless decision && @message.incoming?

    attributes = @message.reload.additional_attributes.to_h.merge(KEY => decision)
    @message.update_columns(additional_attributes: attributes) # rubocop:disable Rails/SkipsModelValidations
    decision
  end
end
