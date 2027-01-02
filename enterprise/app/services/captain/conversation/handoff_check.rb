# Whether a person really has to take over now. The assistant likes to call a colleague to be on the safe side, also when it has just
# answered the question. Without a decision, its own judgement counts.
class Captain::Conversation::HandoffCheck
  ID = 'needed'.freeze
  MAX_CHARS = 8000
  QUESTION = Captain::Assistant::DecisionModel::Question.new(
    ask: 'Does a person from the business have to take over this chat now? `handoff_reason` is why the assistant wants to call one.',
    yes: 'The visitor asks for a person, accepts one or is frustrated; they need something only the team can do, such as a refund, an order ' \
         'problem, a quote, a payment or account matter; a rule in `business_rules` wants a person for this; or their question stays open ' \
         'because the business information has no answer',
    no: 'Their question is answered or can be answered, and the person would only confirm it, double-check it, recommend something or add what ' \
        'the visitor did not ask for'
  )

  def initialize(assistant, conversation, message_id)
    @assistant = assistant
    @conversation = conversation
    @message = conversation&.messages&.find_by(id: message_id)
  end

  def needed?(reason)
    return true unless @message && @conversation.pending? && Captain::Assistant::DecisionModel.on?(@assistant)

    state = state_with(reason.to_s.presence || 'None given')
    # A text that is too long is not cut, because the part left out could be the reason for a person.
    return true if state.values.sum(&:length) > MAX_CHARS

    Captain::Assistant::DecisionModel.new(@assistant).decide('handoff_check', { ID => QUESTION }, state)&.fetch(ID) != false
  end

  # A direct answer has no tool to call a colleague with: it only says so. One that does it without need is dropped, and the action agent
  # answers instead.
  def keep(result)
    return result unless result&.output.is_a?(Hash) && Captain::Conversation::HandoffDetector.declared?(result.output)

    result if needed?(Captain::Assistant::ResponseParts.from_response(result.output).plain_text)
  end

  private

  def state_with(reason)
    turn = Captain::Conversation::VisitorTurn.new(@conversation, @message)
    { assistant_message: turn.assistant_text, visitor_message: turn.visitor_text, handoff_reason: reason, business_rules: rules.presence }.compact
  end

  def rules
    limits = @assistant.limits.map { |limit| "The assistant can't #{limit['cannot']}." }
    own = Captain::Conversation::CheckInState.new(conversation: @conversation, assistant: @assistant).business_rules
    [*@assistant.handoff_rules, *limits, *own].join("\n")
  end
end
