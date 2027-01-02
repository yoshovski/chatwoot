# What the visitor means by the messages this turn answers: asks for a person, refuses to be contacted, or is done. Decided once per turn
# and kept on the message, because a refusal counts for the rest of the chat. A click is kept on the message it answers.
class Captain::Conversation::VisitorMeaning
  KEY = 'captain_meaning'.freeze
  # A decision counts for the whole text, so a longer one is not cut: the word lists read it.
  MAX_CHARS = 8000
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
    ),
    advice_failed: Question.new(
      ask: 'Does `visitor_message` say that what `assistant_message` suggested did not help?',
      yes: 'The suggestion did not work, was tried before or is not what they meant, or they ask for another way',
      no: 'Anything else, such as a new question, a question about how to do it, thanks, or that it worked'
    )
  }.freeze
  QUIET_RULE = Question.new(
    ask: 'Does one of the `business_rules` say that the business does not write again by itself to a visitor who went quiet?',
    yes: "Forbids a message to a visitor who does not answer, or asks to wait longer than #{Captain::Reply::Nudge::LONGER_MIN_SECONDS} seconds " \
         'before one',
    no: 'No rule is about visitors who do not answer, or it only asks for a shorter wait or for a certain wording'
  )

  # What was decided about a message of the visitor, or about the current click on one of ours.
  def self.of(message)
    decision = message.additional_attributes.to_h[KEY].to_h
    message.incoming? || decision['answer'] == message.selected_option_text ? decision : {}
  end

  def self.refusal(additional_attributes) = additional_attributes.to_h.dig(KEY, 'refusal')

  def initialize(assistant:, conversation:, message:)
    @assistant = assistant
    @conversation = conversation
    @message = message
    @turn = Captain::Conversation::VisitorTurn.new(conversation, message)
  end

  # { 'person' =>, 'refusal' =>, 'done' =>, 'advice_failed' =>, 'quiet_rule' => } or nil. quiet_rule is missing when the rules are too long
  # to be read here.
  def decide
    return if @message.nil? || !Captain::Assistant::DecisionModel.on?(@assistant)
    return unless visitor_text.strip.length.between?(1, MAX_CHARS)

    stored || store(Captain::Assistant::DecisionModel.new(@assistant).decide('visitor_meaning', questions, state))
  end

  private

  def questions = ask_about_rules? ? QUESTIONS.merge(quiet_rule: QUIET_RULE) : QUESTIONS
  def ask_about_rules? = rules.length.between?(1, MAX_CHARS)

  def rules
    @rules ||= Captain::Conversation::CheckInState.new(conversation: @conversation, assistant: @assistant).business_rules.join("\n")
  end

  def state
    { assistant_message: @turn.assistant_text, visitor_message: visitor_text, business_rules: (rules if ask_about_rules?) }.compact
  end

  def stored = self.class.of(@message).presence
  def visitor_text = @turn.visitor_text

  # Written for every message, so without the events that automation rules and webhooks listen to.
  def store(decision)
    return unless decision

    decision = decision.stringify_keys
    # Nothing to follow when there are no rules; without this key the rules were not read.
    decision['quiet_rule'] = false if rules.empty?
    decision['answer'] = visitor_text unless @message.incoming?
    attributes = @message.reload.additional_attributes.to_h.merge(KEY => decision)
    @message.update_columns(additional_attributes: attributes) # rubocop:disable Rails/SkipsModelValidations
    decision
  end
end
