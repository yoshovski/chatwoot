# The follow-up the assistant wrote together with a reply, for a visitor who stays but does not answer. It travels on the
# reply and is shown by the widget only when Widget::AttentionService grants it.
module Captain::Reply::Nudge
  KEY = 'captain_if_quiet'.freeze
  READY_KEY = 'captain_nudge_ready'.freeze
  # The assistant picks the wait for each reply. An easy question needs two thirds of the usual time, a visitor who has to measure or
  # look something up three times as much, within the life of a reply. The schema names the seconds for the default waits.
  SHORTER_FACTOR = 2.0 / 3
  SHORTEST_SECONDS = 20
  LONGER_FACTOR = 3
  LONGER_MIN_SECONDS = 90
  MAX_SECONDS = 240

  # nil without a usable text: a complete answer then gets a check-in written when it is due.
  def self.from_response(response, assistant)
    value = response['if_quiet'] if response.is_a?(Hash)
    return unless value.is_a?(Hash) && !silent?(response)

    text = Captain::Conversation::ShownContent.strip(value['text']).squish
    return if !showable?(text, assistant) || Captain::Assistant::ResponseParts.from_response(response).plain_text.squish.include?(text)

    text = Captain::Conversation::ReplySanitizer.new(assistant: assistant).sanitize_prose(text)
    { 'text' => text, 'wait' => value['wait'] } if text.present?
  end

  # The visitor said goodbye, turned down more help or is upset, so nothing may follow the reply.
  def self.silent?(response) = response.is_a?(Hash) && response['if_quiet'].is_a?(Hash) && response['if_quiet']['stay_silent'] == true

  # The follow-up is shown as plain text, so a link in it could not be clicked.
  def self.showable?(text, assistant)
    text.present? && text.length <= Captain::ResponseSchema::IF_QUIET_MAX_LENGTH && !text.match?(Captain::ReplyPolicy::LINK) &&
      !Captain::ReplyPolicy.new(assistant).unsafe?(text)
  end
  private_class_method :showable?

  # Also counts when its text can't be used and a check-in is written later.
  def self.wait_of(response)
    response.dig('if_quiet', 'wait') if response.is_a?(Hash) && response['if_quiet'].is_a?(Hash)
  end

  # For a reply that changed after it was written: its follow-up no longer fits, the decision and the wait still do.
  def self.drop_text!(output)
    output['if_quiet'] = output['if_quiet'].except('text') if output['if_quiet'].is_a?(Hash)
  end

  def self.text_of(message) = message.additional_attributes.to_h.dig(KEY, 'text').presence

  def self.delay_seconds(seconds, wait)
    case wait
    when 'shorter' then (seconds * SHORTER_FACTOR).round.clamp([seconds, SHORTEST_SECONDS].min, seconds)
    when 'longer' then [seconds * LONGER_FACTOR, LONGER_MIN_SECONDS].max.clamp(seconds, [seconds, MAX_SECONDS].max)
    else seconds
    end
  end
end
