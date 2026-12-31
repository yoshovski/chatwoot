# The follow-up the assistant wrote together with a reply, for a visitor who stays but does not answer. It travels on the
# reply and is shown by the widget only when Widget::AttentionService grants it.
module Captain::Reply::Nudge
  KEY = 'captain_if_quiet'.freeze
  READY_KEY = 'captain_nudge_ready'.freeze
  # A visitor who has to measure or look something up gets this much more time, within the life of a reply.
  LONGER_FACTOR = 3
  MAX_SECONDS = 240

  # nil without a usable text: a complete answer then gets a check-in written when it is due.
  def self.from_response(response, assistant)
    value = response['if_quiet'] if response.is_a?(Hash)
    return unless value.is_a?(Hash) && !silent?(response)

    text = Captain::Conversation::ShownContent.strip(value['text']).squish
    return unless showable?(text, assistant)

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

  def self.text_of(message) = message.additional_attributes.to_h.dig(KEY, 'text').presence

  def self.delay_seconds(seconds, nudge)
    return seconds unless nudge.to_h['wait'] == 'longer'

    (seconds * LONGER_FACTOR).clamp(seconds, [seconds, MAX_SECONDS].max)
  end
end
