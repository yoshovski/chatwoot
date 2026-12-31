class Captain::OpenAiMessageBuilderService
  ATTACHMENT_PROMPT = 'Respond to the attachment in this message. ' \
                      'Do not repeat an answer to an earlier text message and do not transfer to a human agent. ' \
                      'Acknowledge what is in the attachment and ask the customer what they need assistance with ' \
                      'or how you can help with it.'.freeze
  SHARED_ATTACHMENT = 'User has shared an attachment'.freeze
  NO_CONTENT = 'Message without content'.freeze

  pattr_initialize [:message!]

  # What the visitor said themselves, without the words this class adds for the model. Nil after a photo without a text.
  def self.visitor_words(text)
    [ATTACHMENT_PROMPT, SHARED_ATTACHMENT, NO_CONTENT].inject(text.to_s) { |words, own| words.sub(own, '') }.strip.presence
  end

  # Extracts text and image URLs from multimodal content array (reverse of generate_content)
  def self.extract_text_and_attachments(content)
    return [content, []] unless content.is_a?(Array)

    text_parts = content.select { |part| part[:type] == 'text' }.pluck(:text)
    image_urls = content.select { |part| part[:type] == 'image_url' }.filter_map { |part| part.dig(:image_url, :url) }
    [text_parts.join(' ').presence, image_urls]
  end

  def generate_content
    parts = []
    parts << text_part(@message.content) if @message.content.present?
    if @message.attachments.any?
      parts << text_part(ATTACHMENT_PROMPT) if @message.content.blank?
      parts.concat(attachment_parts(@message.attachments))
    end

    return NO_CONTENT if parts.blank?
    return parts.first[:text] if parts.one? && parts.first[:type] == 'text'

    parts
  end

  private

  def text_part(text)
    { type: 'text', text: text }
  end

  def image_part(image_url)
    { type: 'image_url', image_url: { url: image_url } }
  end

  def attachment_parts(attachments)
    image_attachments = attachments.where(file_type: :image)
    image_content = image_parts(image_attachments)

    transcription = extract_audio_transcriptions(attachments)
    transcription_part = text_part(transcription) if transcription.present?

    attachment_part = text_part(SHARED_ATTACHMENT) if attachments.where.not(file_type: %i[image audio]).exists?

    [image_content, transcription_part, attachment_part].flatten.compact
  end

  def image_parts(image_attachments)
    image_attachments.each_with_object([]) do |attachment, parts|
      url = get_attachment_url(attachment)
      parts << image_part(url) if url.present?
    end
  end

  def get_attachment_url(attachment)
    return attachment.download_url if attachment.download_url.present?
    return attachment.external_url if attachment.external_url.present?

    attachment.file.attached? ? attachment.file_url : nil
  end

  def extract_audio_transcriptions(attachments)
    audio_attachments = attachments.where(file_type: :audio)
    return '' if audio_attachments.blank?

    audio_attachments.map do |attachment|
      result = Messages::AudioTranscriptionService.new(attachment).perform
      result[:success] ? result[:transcriptions] : ''
    end.join
  end
end
