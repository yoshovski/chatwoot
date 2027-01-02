# What the widget shows of a simulated chat, as text for the AI customer and the grader.
class Captain::Evals::Screen
  QUIET = '(The customer writes nothing for a while.)'.freeze

  def initialize(conversation)
    @conversation = conversation
    @quiet_after = []
  end

  # Marks a silence after the latest message, so that a follow-up can be told from an answer.
  def quiet! = @quiet_after << last_message&.id

  def text
    shown = messages
    shown.flat_map { |message| [line(message, latest: message == shown.last), (QUIET if @quiet_after.include?(message.id))] }.compact.join("\n")
  end

  def last_message = messages.last

  # Buttons stand only under the latest message, and only until one is clicked.
  def buttons_message
    message = last_message
    message if message&.input_select? && message.content_attributes['submitted_values'].blank?
  end

  def open_form = messages.reverse.find { |message| message.form? && message.content_attributes['submitted_values'].blank? }

  def replies_after(id) = messages.count { |message| message.id > id && !message.incoming? }

  def messages
    @conversation.messages.where(private: false, message_type: %i[incoming outgoing template]).reorder(:id).to_a
  end

  private

  def line(message, latest:)
    return "Customer: #{message.content}" if message.incoming?

    body = ["Assistant: #{message.content}", *extras(message, latest: latest)].compact_blank.join("\n")
    clicked = message.selected_option_text if message.input_select?
    clicked ? "#{body}\nCustomer (clicked): #{clicked}" : body
  end

  def extras(message, latest:)
    attributes = message.content_attributes
    items = attributes['items'].to_a
    return items.map { |item| card(item) } if message.cards?
    return [form(attributes, items)] if message.form?

    ["[Buttons: #{items.pluck('title').join(' | ')}]"] if message.input_select? && latest
  end

  def card(item)
    buttons = item['actions'].to_a.map { |action| "#{action['text']}: #{action['uri']}" }
    "[Product card: #{[item['title'], item['description'], *buttons].compact_blank.join(' | ')}]"
  end

  def form(attributes, items)
    fields = items.pluck('name').join(', ')
    attributes['submitted_values'].present? ? "[Contact form, sent: #{fields}]" : "[Contact form: #{fields}]"
  end
end
