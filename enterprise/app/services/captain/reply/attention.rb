# Stamps a widget reply with what it asks of the visitor, so the widget knows whether to point at a waiting
# question or, once the answer is complete, offer "anything else?". Buttons alone never mean an answer is required;
# a reply that already offers a next step needs no extra offer; anything unclear stays quiet. The assistant can write the
# follow-up itself, or say that silence is right (Captain::Reply::Nudge).
module Captain::Reply::Attention
  INTENT_KEY = 'captain_attention_intent'.freeze
  DELAYS_KEY = 'captain_attention_delays'.freeze
  FOLLOW_UP_INTENTS = { 'next_step' => 'offered', 'clarification' => 'awaiting_answer', 'qualification' => 'awaiting_answer' }.freeze

  def self.stamp(payloads, response:, assistant:, suppressed: false)
    policy = Captain::ReplyPolicy.new(assistant)
    nudge = Captain::Reply::Nudge.from_response(response, assistant)
    intent = permitted_intent(suppressed ? 'none' : intent_for(payloads, response), policy)
    intent = decided_intent(intent, nudge, response, policy)
    nudge = shown(nudge, intent)
    attributes = { INTENT_KEY => intent, DELAYS_KEY => delays(assistant, Captain::Reply::Nudge.wait_of(response)) }
    written = nudge ? { Captain::Reply::Nudge::KEY => nudge, Captain::Reply::Nudge::READY_KEY => true } : {}
    payloads.each_with_index.map do |payload, index|
      final = index == payloads.size - 1
      payload.merge(additional_attributes: payload[:additional_attributes].to_h.merge(attributes, 'captain_reply_final' => final)
                                                                         .merge(final ? written : {}))
    end
  end

  # For the contact form below a handoff. The visitor may leave it empty, so it can be followed like a complete answer.
  def self.after_contact_form(assistant, wait = nil)
    { INTENT_KEY => permitted_intent('answer_complete', Captain::ReplyPolicy.new(assistant)),
      DELAYS_KEY => delays(assistant, wait), 'captain_reply_final' => true }
  end

  # The wait was decided together with the reply. A message without one gets the usual wait.
  def self.seconds_before(kind, message, assistant)
    attributes = message.additional_attributes.to_h
    wait = attributes.dig(Captain::Reply::Nudge::KEY, 'wait')
    (attributes.dig(DELAYS_KEY, kind) || delays(assistant, wait).fetch(kind)) / 1000
  end

  def self.shown(nudge, intent)
    nudge if intent.in?(%w[awaiting_answer answer_complete])
  end

  def self.permitted_intent(intent, policy)
    return 'none' if intent.in?(%w[answer_complete awaiting_answer]) && !policy.optional?

    intent
  end

  # A written follow-up makes an offered next step a question worth asking again. Nothing follows a goodbye, but a question
  # stays open even then.
  def self.decided_intent(intent, nudge, response, policy)
    return 'none' if intent == 'answer_complete' && Captain::Reply::Nudge.silent?(response)

    intent == 'offered' && nudge && policy.optional? ? 'awaiting_answer' : intent
  end

  def self.delays(assistant, wait)
    { 'question' => Captain::Behaviour.widget_check_in_awaiting_seconds(assistant),
      'check_in' => Captain::Behaviour.widget_check_in_completed_seconds(assistant) }
      .transform_values { |seconds| Captain::Reply::Nudge.delay_seconds(seconds, wait) * 1000 }
  end

  def self.intent_for(payloads, response)
    return 'none' if payloads.any? { |payload| payload[:content_type] == 'form' }

    follow_up = response['follow_up'] if response.is_a?(Hash)
    return FOLLOW_UP_INTENTS.fetch(follow_up['kind'], 'none') if follow_up.is_a?(Hash)

    segment_intent(payloads)
  end

  def self.segment_intent(payloads)
    kinds = payloads.flat_map { |payload| Array(payload.dig(:additional_attributes, Captain::Reply::Plan::SEGMENT_KINDS_KEY)).map(&:to_s) }
    return 'none' if kinds.include?('confirmation')
    return 'awaiting_answer' if kinds.include?('question')
    return 'none' if payloads.any? { |payload| Captain::Reply::Question.trailing?(payload[:content]) }

    'answer_complete'
  end

  private_class_method :shown, :permitted_intent, :decided_intent, :delays, :intent_for, :segment_intent
end
