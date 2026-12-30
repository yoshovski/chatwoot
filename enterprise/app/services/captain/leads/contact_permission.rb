# Business interest, a submitted lead and permission to send a template are separate facts.
# Only a direct visitor request can authorize email. A form authorizes its own inquiry only.
class Captain::Leads::ContactPermission
  REFUSAL = Regexp.union(
    /\A(?:please )?(?:stop|unsubscribe|basta|parar|detener|stopp|abmelden)(?: please)?[.!]?\z/i,
    /\b(?:no further (?:messages|e-?mails?)|stop (?:messaging|writing|sending)|don['’]t (?:message|write) me)\b/i,
    /\b(?:no más (?:mensajes|correos)|no me mandes|no me llames|no quiero recibir|no envíes|solo aquí)\b/i,
    /\b(?:non mandarmi|non chiamarmi|non voglio ricevere|solo (?:qui|in chat)|keine weiteren|nicht mehr (?:schreiben|anrufen))\b/i,
    /\b(?:do not|don't|don’t|never|stop|no more)\s+(?:send|contact|e-?mail|call|follow[ -]?up)/i,
    # "I got no email confirmation" reports a missing email.
    /(?<!got[ ]|received[ ]|there[ ]is[ ]|there[ ]was[ ])\bno\s+(?:contact(?:s|ing|ar\w*|en|e|es)?|e-?mail(?:s|ing)?|call(?:s|ing)?|follow[ -]?ups?)\b
     (?!\s+(?:confirmation|address|yet|arrived|came))/ix,
    /\b(?:chat only|only (?:here|in chat)|keep (?:it|this) in chat|unsubscribe)\b/i,
    # "No thanks, not that color. Do you have it in blue?" turns down a product and keeps talking.
    /\bno (?:thanks|thank you)\b(?!,? not (?:that|this|the|those|these)\b(?!.*\b(?:e-?mails?|mail|newsletter|contact|call)\b).*[?？؟])/i,
    /\b(?:no me (?:contact|escrib|enví)|no quiero (?:corre|email)|solo (?:por |en )?chat|non (?:scriv|contatt|inviar)|niente email)/i,
    /\b(?:keine? (?:e-?)?mails?(?! (?:bekommen|erhalten|angekommen))|nicht (?:kontaktieren|anschreiben)|nur (?:hier|im chat))\b/i,
    /\bne (?:m['’]|me )(?:écri|envoy|appel|rappel|contact)\p{L}* p(?:as|lus)\b/i,
    /\b(?:pas (?:d['’]e-?|de )mails?(?! (?:reçu|de confirmation))|uniquement dans le chat)\b/i,
    /\b(?:não me (?:envie|mande|ligue|escreva|contate|contacte)m?|não quero (?:receber )?e-?mails?|sem e-?mails?(?! de confirmação)|só no chat)\b/i,
    /\b(?:geen (?:e-?)?mails?(?! (?:ontvangen|gekregen|gehad|gezien))|geen contact(?! (?:gehad|gekregen|mogelijk)))\b/i,
    /\b(?:niet (?:mailen|bellen|contacteren)|alleen in de chat)\b/i,
    # "Is the warranty only valid here?" uses the same words, so they count only on their own.
    /\A(?:uniquement ici|só aqui|alleen hier)[.!]?\z/i
  )
  REQUEST = Regexp.union(
    /(?:please )?(?:email me|send me (?:an email|the (?:details|quote|information) by email)|contact me by email)(?: please)?/i,
    /(?:por favor )?(?:escríbeme|contáctame|envíame los detalles) por (?:correo|email)/i,
    /(?:bitte )?(?:schreiben sie mir eine e-?mail|kontaktieren sie mich per e-?mail)/i,
    /(?:contattami (?:via|per) email|mandami (?:un'email|una mail))/i
  )

  attr_reader :latest_visitor_text

  def initialize(conversation)
    @conversation = conversation
  end

  def declined? = decision == :declined
  def email_permitted? = decision == :email

  def email_request_id
    decision
    @request_id
  end

  def delivery_reference
    return unless email_request_id

    contact = @conversation.contact
    Digest::SHA256.hexdigest([@conversation.id, contact.id, contact.email, @request_id].to_json)
  end

  def decision
    @request_id = nil
    @latest_visitor_text = nil
    return :unknown unless @conversation

    each_visitor_turn do |id, text, at, attributes, offer|
      remember_latest(text, attributes)
      verdict = verdict(id, text.to_s.squish, offer)
      return :declined if verdict == :declined
      next if verdict.nil? || attributes['deleted']

      return :unknown if at < 24.hours.ago

      @request_id = id
      return :email
    end
    :unknown
  end

  private

  def verdict(id, text, offer)
    answer = answer_to_offer(id, text, offer)
    return :declined if answer == :no || text.match?(REFUSAL)

    :email if answer == :yes || text.match?(/\A#{REQUEST}[.!]?\z/o)
  end

  # A yes or no counts only as the answer to our own question whether the team may send an email.
  def answer_to_offer(id, text, clicked_offer)
    accepted = Captain::Leads::EmailOffer.accepted?(text, button: clicked_offer.present?)
    return unless accepted || Captain::Leads::EmailOffer.refused?(text)
    return unless clicked_offer || offered_before?(id)

    accepted ? :yes : :no
  end

  def offered_before?(id)
    asked, earlier = public_messages.where(id: ...id).reorder(id: :desc).limit(2).to_a
    # A follow-up that asks nothing leaves the question before it open.
    asked = earlier if widget_follow_up?(asked) && !Captain::Reply::Question.trailing?(asked.content)
    asked.present? && asked.outgoing? && asked.sender_type == 'Captain::Assistant' && Captain::Leads::EmailOffer.asked?(asked.content)
  end

  def widget_follow_up?(message)
    message && message.additional_attributes.to_h[Captain::Conversation::CheckInState::ATTRIBUTE_KEY] ==
      Captain::Conversation::CheckInState::WIDGET_FOLLOW_UP
  end

  def public_messages = @conversation.messages.where(private: false, message_type: [:incoming, :outgoing])

  def remember_latest(text, attributes)
    return if @latest_visitor_text || attributes['deleted']

    @latest_visitor_text = text.to_s
  end

  def each_visitor_turn
    clicks = clicked_offers
    each_visitor_message do |row|
      yield(*clicks.shift) while clicks.any? && clicks.first.first > row.first
      yield(*row)
    end
    clicks.each { |click| yield(*click) }
  end

  # Read newest first. A short chat needs a single query, while an older refusal
  # must still be found when a long conversation has no newer explicit decision.
  def each_visitor_message(&)
    messages = @conversation.messages.incoming.where(sender_type: 'Contact', sender_id: @conversation.contact_id, private: false,
                                                     account_id: @conversation.account_id, inbox_id: @conversation.inbox_id)
    scope = messages.reorder(id: :desc).limit(50)
    page = scope
    loop do
      rows = page.pluck(:id, :content, :created_at, :content_attributes)
      rows.each(&)
      break if rows.size < 50

      page = scope.where('messages.id < ?', rows.last.first)
    end
  end

  # A click is stored on our message, not as a message of the visitor.
  def clicked_offers
    buttons = public_messages.outgoing.where(content_type: :input_select, sender_type: 'Captain::Assistant').reorder(id: :desc).limit(20)
    buttons.filter_map do |message|
      answer = message.selected_option_text
      [message.id, answer, message.updated_at, {}, message] if answer.present? && Captain::Leads::EmailOffer.asked?(message.content)
    end
  end
end
