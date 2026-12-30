# Cards, buttons and forms are messages without words. The model gets a short record of them in its history, so it knows
# what "the second one" or "yes" refers to. The record is for the model only and never part of a reply.
module Captain::Conversation::ShownContent
  BLOCK = %r{\s*<shown_to_visitor\b[^>]*>.*?</shown_to_visitor>}m
  TAG = %r{</?shown_to_visitor\b[^>]*>}
  PRODUCT_LINK = %r{/products/([a-z0-9][a-z0-9_-]*)}i
  DESCRIPTION_CHARS = 80

  # The text the model reads for a message: a card message holds only its first title, so its record replaces the text.
  def self.describe(content, message)
    # Only the app writes these records; a visitor who types one is not believed.
    return without_tags(content) if message.incoming?
    return content unless content.nil? || content.is_a?(String)

    note = note(message)
    return content unless note
    return note if message.content.blank? || message.content_type.in?(%w[cards article])

    "#{content}\n#{note}"
  end

  def self.note(message)
    items = Array(message.content_attributes.to_h['items']).grep(Hash)
    return if items.empty? || !message.outgoing? || message.deleted

    case message.content_type
    when 'cards', 'article' then products(items, message)
    when 'input_select' then buttons(items, message)
    when 'form' then form(items, message)
    end
  end

  # Repeated, because removing one tag can put the halves of another together. A message with files is a list of parts.
  def self.without_tags(content)
    return content.map { |part| part[:text] ? part.merge(text: without_tags(part[:text])) : part } if content.is_a?(Array)
    return content unless content.nil? || content.is_a?(String)

    text = content.to_s
    text = text.gsub(TAG, '') while text.match?(TAG)
    text
  end

  # A model sometimes copies what it reads: a whole record goes, a stray tag goes without its text.
  def self.strip(text) = text.to_s.gsub(BLOCK, '').gsub(TAG, '')

  def self.products(items, message)
    handles = Array(message.additional_attributes.to_h['product_handles'])
    return if handles.empty?

    lines = items.each_with_index.map do |item, index|
      facts = [plain(item['title']), plain(item['description']).truncate(DESCRIPTION_CHARS).presence, handle_label(item, index, items, handles)]
      "#{index + 1}. #{facts.compact.join(' | ')}"
    end
    text = lines.join("\n")
    text = Captain::ReplyPolicy.new(message.sender).redact(text) if message.sender.is_a?(Captain::Assistant)
    block('product cards', "\n#{text}\n")
  end

  # A reply with cards and articles stores the handles of both on each message, so the link decides.
  def self.handle_label(item, index, items, handles)
    link = item['link'] || Array(item['actions']).first.to_h['uri']
    handle = link.to_s[PRODUCT_LINK, 1] || (handles[index] if handles.size == items.size)
    "handle:#{handle}" if handle && handles.any? { |shown| shown.casecmp?(handle) }
  end

  # A clicked button follows as the visitor's own message.
  def self.buttons(items, message)
    block('buttons', items.map { |item| plain(item['title']) }.compact_blank.join(' | ')) if message.selected_option_text.blank?
  end

  def self.form(items, message)
    state = message.content_attributes.to_h['submitted_values'].present? ? 'submitted' : 'not submitted'
    block('form', "#{items.pluck('name').compact.join(', ')}; #{state}")
  end

  def self.block(type, text) = "<shown_to_visitor type=\"#{type}\">#{text}</shown_to_visitor>"
  def self.plain(text) = text.to_s.tr('<>|', ' ').squish

  private_class_method :products, :handle_label, :buttons, :form, :block, :plain
end
