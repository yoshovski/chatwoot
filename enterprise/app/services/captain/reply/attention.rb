# Stamps a widget reply with what it asks of the visitor, so the widget knows whether to point at a waiting
# question or, once the answer is complete, offer "anything else?". Buttons alone never mean an answer is required;
# a reply that already offers a next step needs no extra offer; anything unclear stays quiet. When the assistant decided
# itself what happens after a silence (Captain::Reply::Nudge), its decision wins over these defaults.
module Captain::Reply::Attention
  INTENT_KEY = 'captain_attention_intent'.freeze
  FOLLOW_UP_INTENTS = { 'next_step' => 'offered', 'clarification' => 'awaiting_answer', 'qualification' => 'awaiting_answer' }.freeze

  def self.stamp(payloads, response:, assistant:, suppressed: false)
    policy = Captain::ReplyPolicy.new(assistant)
    nudge = Captain::Reply::Nudge.from_response(response, assistant)
    intent = permitted_intent(suppressed ? 'none' : intent_for(payloads, response), policy)
    intent = decided_intent(intent, nudge, policy) if nudge
    nudge = shown(nudge, intent)
    attributes = { INTENT_KEY => intent, 'captain_attention_delays' => delays(assistant, nudge) }
    written = nudge ? { Captain::Reply::Nudge::KEY => nudge, Captain::Reply::Nudge::READY_KEY => true } : {}
    payloads.each_with_index.map do |payload, index|
      final = index == payloads.size - 1
      payload.merge(additional_attributes: payload[:additional_attributes].to_h.merge(attributes, 'captain_reply_final' => final)
                                                                         .merge(final ? written : {}))
    end
  end

  def self.shown(nudge, intent)
    nudge if nudge.to_h['text'].present? && intent.in?(%w[awaiting_answer answer_complete])
  end

  def self.permitted_intent(intent, policy)
    return 'none' if intent == 'answer_complete' && !policy.optional?
    return 'none' if intent == 'awaiting_answer' && !policy.reminder?

    intent
  end

  # A written follow-up makes an offered next step a question worth asking again; a deliberate null keeps a complete
  # answer quiet. Forms, handoffs and confirmations never get one.
  def self.decided_intent(intent, nudge, policy)
    return 'none' if intent == 'answer_complete' && nudge['text'].blank?

    intent == 'offered' && nudge['text'].present? && policy.optional? ? 'awaiting_answer' : intent
  end

  def self.delays(assistant, nudge)
    { 'question' => Captain::Behaviour.widget_check_in_awaiting_seconds(assistant),
      'check_in' => Captain::Behaviour.widget_check_in_completed_seconds(assistant) }
      .transform_values { |seconds| Captain::Reply::Nudge.delay_seconds(seconds, nudge) * 1000 }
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
