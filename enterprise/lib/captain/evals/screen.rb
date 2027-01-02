# What the widget shows of a simulated chat, as text for the AI customer and the grader.
class Captain::Evals::Screen
  QUIET = '(The customer writes nothing for a while.)'.freeze

  def initialize(conversation)
    @conversation = conversation
    @notes = Hash.new { |notes, id| notes[id] = [] }
  end

  # What the customer does without writing: a silence, a click or a sent form. It stands after the latest message of that moment,
  # so that a follow-up can be told from an answer.
  def note(text) = @notes[last_message&.id] << text

  def text
    shown = messages
    [*@notes.fetch(nil, []), *shown.flat_map { |message| [line(message, latest: message == shown.last), *@notes.fetch(message.id, [])] }].join("\n")
  end

  def last_message = messages.last

  # Buttons stand only under the latest message, and only until one is clicked.
  def buttons_message
    message = last_message
    message if message&.input_select? && message.content_attributes['submitted_values'].blank?
  end

  def open_form = messages.reverse.find { |message| message.form? && message.content_attributes['submitted_values'].blank? }

  # The automatic welcome comes before the answer and is none.
  def replies_after(id) = messages.count { |message| message.id > id && !message.incoming? && !welcome?(message) }

  def messages
    @conversation.messages.where(private: false, message_type: %i[incoming outgoing template]).reorder(:id).to_a
  end

  private

  def line(message, latest:)
    return "Customer: #{message.content}" if message.incoming?

    ["Assistant: #{message.content}", *extras(message, latest: latest)].compact_blank.join("\n")
  end

  def welcome?(message)
    attributes = message.additional_attributes
    attributes[Captain::Reply::Plan::SEGMENT_KINDS_KEY] == Captain::Reply::EarlyWelcome::KINDS && !attributes.key?('captain_reply_final')
  end

  def extras(message, latest:)
    items = message.content_attributes['items'].to_a
    return items.map { |item| card(item) } if message.cards?
    return ["[Contact form: #{items.pluck('name').join(', ')}]"] if message.form?

    ["[Buttons: #{items.pluck('title').join(' | ')}]"] if message.input_select? && latest
  end

  def card(item)
    buttons = item['actions'].to_a.map { |action| "#{action['text']}: #{action['uri']}" }
    "[Product card: #{[item['title'], item['description'], *buttons].compact_blank.join(' | ')}]"
  end
end
