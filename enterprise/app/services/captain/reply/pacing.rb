# Stamps the payloads of one widget reply so the widget reveals them like a person typing (Captain::Behaviour has the
# timings). captain_reply_id is shared by the bubbles of the reply; captain_reveal_offset_ms counts from the arrival
# of its first bubble in the widget. Other channels and the dashboard show every bubble at once. A reply that follows
# the early welcome (after:) continues that welcome's reply: the same id, and its first bubble comes a bubble pause
# after the welcome (or at once when generation took longer).
module Captain::Reply::Pacing
  REPLY_ID_KEY = 'captain_reply_id'.freeze
  OFFSET_KEY = 'captain_reveal_offset_ms'.freeze
  # A question with buttons is read like any other text.
  TEXT_CONTENT_TYPES = [nil, 'text', 'input_select'].freeze
  # Messages posted this close together reach the visitor as one reply.
  SAME_REPLY = 10.seconds

  def self.stamp(payloads, responding_to:, after: nil, now: Time.current)
    reply_id = after ? after.additional_attributes[REPLY_ID_KEY] : SecureRandom.uuid
    offset = after ? offset_after(after, payloads.first, now) : first_offset(responding_to, now)
    payloads.each_with_index.map do |payload, index|
      offset += pause_before(payload) if index.positive?
      attributes = payload[:additional_attributes].to_h.merge(REPLY_ID_KEY => reply_id, OFFSET_KEY => offset)
      payload.merge(additional_attributes: attributes)
    end
  end

  # For a message that is posted on its own right after a reply, such as the contact form below a handoff: it comes a pause
  # after the last bubble. Without a reply just before it, it shows at once.
  def self.following(previous, payload, now: Time.current)
    return {} if previous.nil? || previous.created_at < now - SAME_REPLY

    attributes = previous.additional_attributes.to_h
    { REPLY_ID_KEY => attributes[REPLY_ID_KEY] || SecureRandom.uuid, OFFSET_KEY => attributes[OFFSET_KEY].to_i + pause_before(payload) }
  end

  # The rest of the minimum typing time, counted from the visitor's message (generation usually took longer).
  def self.first_offset(responding_to, now)
    return 0 unless responding_to

    elapsed_ms = ((now - responding_to.created_at) * 1000).round
    [Captain::Behaviour::REPLY_MIN_TYPING_MS - elapsed_ms, 0].max
  end

  # Counted from the welcome's arrival in the widget, like every offset of its reply.
  def self.offset_after(welcome, payload, now)
    welcome_offset = welcome.additional_attributes[OFFSET_KEY].to_i
    [welcome_offset + pause_before(payload), ((now - welcome.created_at) * 1000).round + welcome_offset].max
  end

  def self.pause_before(payload)
    return Captain::Behaviour::REPLY_ATTACHMENT_PAUSE_MS unless TEXT_CONTENT_TYPES.include?(payload[:content_type]&.to_s)

    Captain::Behaviour.bubble_pause_ms(payload[:content])
  end

  private_class_method :first_offset, :offset_after, :pause_before
end
