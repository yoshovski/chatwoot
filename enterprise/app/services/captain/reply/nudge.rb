# The follow-up the assistant wrote together with a reply, for a visitor who stays but does not answer. It travels on the
# reply and is shown by the widget only when Widget::AttentionService grants it.
module Captain::Reply::Nudge
  KEY = 'captain_if_quiet'.freeze
  READY_KEY = 'captain_nudge_ready'.freeze
  # A visitor who has to measure or look something up gets this much more time, within the life of a reply.
  LONGER_FACTOR = 3
  MAX_SECONDS = 240

  # nil when the model had no say (an older reply, another schema); { 'text' => nil } when it chose to stay quiet.
  def self.from_response(response, assistant)
    return unless response.is_a?(Hash) && response.key?('if_quiet')

    value = response['if_quiet']
    text = Captain::Conversation::ShownContent.strip(value['text']).squish if value.is_a?(Hash)
    return { 'text' => nil } unless showable?(text, assistant)

    text = Captain::Conversation::ReplySanitizer.new(assistant: assistant).sanitize_prose(text)
    { 'text' => text.presence, 'wait' => value['wait'] }
  end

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
