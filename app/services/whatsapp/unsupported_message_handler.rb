module Whatsapp::UnsupportedMessageHandler
  MEDIA_TYPES = %w[image audio video voice document sticker].freeze

  private

  def create_unsupported_message(message)
    process_in_reply_to(message)
    create_message(message, source_id: message[:id])
    @message.content = I18n.t('conversations.messages.whatsapp.unsupported_message')
    @message.is_unsupported = true
    error = whatsapp_error(message)
    @message.content_attributes[:whatsapp_error] = error if error.present?
    @message.save!
  end

  # Keep the diagnostic fields, never the full webhook or a contact identifier.
  def whatsapp_error(message)
    error = message[:errors]&.first
    return if error.blank?

    {
      code: error[:code],
      title: error[:title].presence || error[:message].presence,
      details: error.dig(:error_data, :details).presence
    }.compact
  end

  def recover_unsupported_message
    return if outgoing_echo || !@message.is_unsupported || !recoverable_payload?

    @message.with_lock do
      next unless recoverable_placeholder?

      @conversation = @message.conversation
      @contact_inbox = @conversation.contact_inbox
      @contact = @conversation.contact
      next if @contact.blocked? || !same_whatsapp_sender?

      create_messages(placeholder: @message)
    end
  end

  def recoverable_placeholder?
    @message.is_unsupported && @message.incoming? && !@message.deleted && @message.source_id == messages_data.first[:id]
  end

  def same_whatsapp_sender?
    # Prefer identifiers on this message. The contacts array can be absent on redelivery.
    contact = @processed_params[:contacts]&.first || {}
    message = messages_data.first
    identifiers = {
      wa_id: message[:from].presence || contact[:wa_id],
      user_id: message[:from_user_id].presence || contact[:user_id],
      parent_user_id: message[:from_parent_user_id].presence || contact[:parent_user_id]
    }
    incoming_message_source_ids(identifiers).include?(@contact_inbox.source_id)
  end

  def recoverable_payload?
    message = messages_data.first
    return false if message[:errors].present?

    case message_type
    when 'text', 'interactive', 'button' then message_content(message).present?
    when 'contacts' then message[:contacts].present?
    when 'location' then message.dig(:location, :latitude).present? && message.dig(:location, :longitude).present?
    when *MEDIA_TYPES then message.dig(message_type, :id).present?
    end
  end
end
