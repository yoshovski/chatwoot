# The model can repeat a pair supplied by the visitor, never choose the identity to look up.
# SAT is the verifier. Its tenant-scoped track-order operation checks both fields atomically.
class Captain::Conversation::OrderIdentity
  # Numeric references may acquire a store prefix or suffix in the verified response.
  # A visitor-supplied prefix must match exactly. Never truncate a second number.
  REFERENCE_BODY = /(?:[a-z][a-z_-]{0,15})?[0-9]{1,20}(?:[-_][a-z]{1,10})?/i
  NUMBER = /\A#?#{REFERENCE_BODY}\z/
  EMAIL = %r{[a-z0-9.!#$%&'*+/=^_`{|}~-]+@[a-z0-9.-]+\.[a-z]{2,}}i
  LABEL = /(?:order|pedido|ordine|bestellung)\s*(?:number|no\.?|n[º°])?\s*[:#]?\s*/i
  REFERENCE = /(?<![[:alnum:]_-])(?:#|#{LABEL})(#{REFERENCE_BODY})(?![[:alnum:]_-])/i

  def self.store_match?(requested, returned)
    return false unless returned.is_a?(String) && returned.match?(NUMBER)

    reference = requested.delete_prefix('#')
    return true if reference.casecmp?(returned.delete_prefix('#'))

    reference.match?(/\A[0-9]+\z/) && returned.scan(/[0-9]+/) == [reference]
  end

  def initialize(account_id:, conversation_id:, message_id:)
    @account_id = account_id
    @conversation_id = conversation_id
    @message_id = message_id
  end

  def supplied?
    fields.present?
  end

  def matches?(number, email)
    supplied? && fields == [number.delete_prefix('#').downcase, email.downcase]
  end

  private

  def fields
    return @fields if defined?(@fields)

    @fields = extract
  end

  def extract
    return unless @account_id && @conversation_id && @message_id

    texts = recent_texts
    return unless identity_turn?(texts.first)

    unique_pair(texts)
  end

  def unique_pair(texts)
    references = texts.flat_map { |text| numbers(text) }.uniq
    emails = texts.flat_map { |text| text.scan(EMAIL) }.map(&:downcase).uniq
    return unless references.one? && emails.one? && valid_email?(emails.first)

    [references.first, emails.first]
  end

  def identity_turn?(text)
    text.present? && (numbers(text).any? || text.match?(EMAIL))
  end

  # Re-read the scoped visitor, address and last two messages in a single
  # statement on both sides of the external operation, even under query caching.
  def recent_messages
    Message.uncached do
      Message.incoming.joins(conversation: :contact)
             .where(private: false, account_id: @account_id, conversation_id: @conversation_id,
                    conversations: { account_id: @account_id }, contacts: { account_id: @account_id })
             .where('messages.inbox_id = conversations.inbox_id')
             .select('messages.id, messages.content, messages.content_attributes, messages.created_at, messages.sender_type, messages.sender_id',
                     'conversations.contact_id AS visitor_id, contacts.email AS checkout_email')
             .reorder(id: :desc).limit(2).to_a
    end
  end

  def recent_texts
    messages = recent_messages
    return [] unless messages.first&.id == @message_id

    @known_email = messages.first.checkout_email
    recent = messages.take_while { |message| recent_contact_message?(message) }
    texts = recent.map { |m| m.content.to_s.strip }
    return [] if texts.any? { |text| text.count('@') != text.scan(EMAIL).size }

    texts
  end

  def recent_contact_message?(message)
    !message.deleted && message.sender_type == 'Contact' && message.sender_id == message.visitor_id && message.created_at >= 10.minutes.ago
  end

  def valid_email?(email)
    return false unless email.match?(URI::MailTo::EMAIL_REGEXP) && email.exclude?('..')
    return false if email.start_with?('.') || email.include?('.@')

    @known_email.blank? || @known_email.casecmp?(email)
  end

  def numbers(text)
    return [text.delete_prefix('#').downcase] if text.match?(NUMBER) && (text.start_with?('#') || text.match?(/\A\d+\z/))

    text.gsub(EMAIL, '').scan(REFERENCE).flatten.map(&:downcase)
  end
end
