# Business interest, a submitted lead and permission to send a template are separate facts.
# Only a direct visitor request can authorize email. A form authorizes its own inquiry only.
class Captain::Leads::ContactPermission
  # One word that always ends contact, whatever a model makes of it.
  OPT_OUT = /\A(?:please )?(?:stop|unsubscribe|basta|parar|detener|stopp|abmelden)(?: please)?[.!]?\z/i
  # For messages without a decision of Captain::Conversation::VisitorMeaning.
  REFUSAL = Regexp.union(
    OPT_OUT,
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

  # "No thanks" and nothing but a goodbye. Whatever else follows it keeps it a refusal.
  NOTHING_ELSE = /\Ano,?\ (?:thanks|thank\ you)
                  (?:[,.!\s]+(?:that(?:['’]s|\ is)\ (?:all|it|everything)|i(?:['’]m|\ am)\ (?:good|fine|all\ set)|all\ good|(?:good)?bye|
                              have\ a\ (?:nice|good|great)\ (?:day|evening|weekend)))*[.!\s]*\z/ix
  # Only a question that plainly asks for more counts. With one of these words it may offer to get in touch.
  ANYTHING_ELSE = /\b(?:any|some)thing else\b/i
  CONTACT = /\b(?:e-?mail|mail|inbox|call|phone|number|whats|sms|text|messag|contact|reach|touch|back|follow|detail|colleague|team|someone|
               send|shar|notif|remind|updat|newsletter)/ix

  # refused: what Captain::Conversation::VisitorMeaning decided about the message, or nil. offer: our message, when the turn is a click on it.
  Turn = Data.define(:id, :text, :at, :attributes, :offer, :refused)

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

    each_visitor_turn do |turn|
      remember_latest(turn.text, turn.attributes)
      verdict = verdict(turn, turn.text.to_s.squish)
      return :declined if verdict == :declined
      next if verdict.nil? || turn.attributes['deleted']

      return :unknown if turn.at < 24.hours.ago

      @request_id = turn.id
      return :email
    end
    :unknown
  end

  private

  def verdict(turn, text)
    answer = answer_to_offer(turn.id, text, turn.offer)
    return :declined if answer == :no || text.match?(OPT_OUT)
    return :declined if turn.refused.nil? ? refusal?(turn.id, text, turn.offer) : turn.refused

    :email if answer == :yes || text.match?(/\A#{REQUEST}[.!]?\z/o)
  end

  # "No thanks" to our "anything else?" ends the help, not the contact: the visitor may still leave their details.
  # A clicked button always answers the offer it stands under.
  def refusal?(id, text, clicked_offer)
    text.match?(REFUSAL) && !(clicked_offer.nil? && text.match?(NOTHING_ELSE) && asked_for_more_before?(id))
  end

  # The message before is the check-in after a complete answer or an empty contact form, not a question in other words, or
  # the reply to a thanks that ends with this question.
  def asked_for_more_before?(id)
    asked, reply = public_messages.where(id: ...id).reorder(id: :desc).limit(2).to_a
    return false unless own_text?(asked)
    return closes_with_anything_else?(asked) unless asked.additional_attributes.to_h.key?(Captain::Conversation::CheckInState::ATTRIBUTE_KEY)
    return false unless asked.widget_follow_up? && asked.content.match?(ANYTHING_ELSE) && !asked.content.match?(CONTACT)

    reply&.additional_attributes.to_h[Captain::Reply::Attention::INTENT_KEY] == 'answer_complete'
  end

  def own_text?(message) = message.present? && message.outgoing? && message.sender_type == 'Captain::Assistant' && message.content.present?

  # An offer to get in touch may stand in an earlier bubble of the same reply.
  def closes_with_anything_else?(message)
    return false unless Captain::Reply::Question.last(message.content).match?(ANYTHING_ELSE)

    reply_id = message.additional_attributes.to_h[Captain::Reply::Pacing::REPLY_ID_KEY]
    texts = reply_id ? public_messages.where("additional_attributes->>'captain_reply_id' = ?", reply_id).pluck(:content) : []
    [message.content, *texts].none? { |text| text.to_s.match?(CONTACT) }
  end

  # A yes or no counts only as the answer to our own question whether the team may send an email.
  def answer_to_offer(id, text, clicked_offer)
    accepted = Captain::Leads::EmailOffer.accepted?(text, button: clicked_offer.present?)
    return unless accepted || Captain::Leads::EmailOffer.refused?(text)
    return unless clicked_offer || offered_before?(id, accepted: accepted)

    accepted ? :yes : :no
  end

  def offered_before?(id, accepted: true)
    asked, earlier = public_messages.where(id: ...id).reorder(id: :desc).limit(2).to_a
    return email_offer?(asked) unless asked&.widget_follow_up?
    # A no turns down an offer in the follow-up and one before it.
    return email_offer?(asked) || email_offer?(earlier) unless accepted

    # A yes may be for the follow-up itself, such as "Still there?", so it accepts the offer before it only when the
    # follow-up asks nothing.
    email_offer?(asked.content.to_s.match?(/[?？؟]/) ? asked : earlier)
  end

  def email_offer?(message) = own_text?(message) && Captain::Leads::EmailOffer.asked?(message.content)

  def public_messages = @conversation.messages.where(private: false, message_type: [:incoming, :outgoing])

  def remember_latest(text, attributes)
    return if @latest_visitor_text || attributes['deleted']

    @latest_visitor_text = text.to_s
  end

  def each_visitor_turn(&)
    clicks = clicked_offers
    each_visitor_message do |turn|
      yield clicks.shift while clicks.any? && clicks.first.id > turn.id
      yield turn
    end
    clicks.each(&)
  end

  # Read newest first. A short chat needs a single query, while an older refusal
  # must still be found when a long conversation has no newer explicit decision.
  def each_visitor_message
    messages = @conversation.messages.incoming.where(sender_type: 'Contact', sender_id: @conversation.contact_id, private: false,
                                                     account_id: @conversation.account_id, inbox_id: @conversation.inbox_id)
    scope = messages.reorder(id: :desc).limit(50)
    page = scope
    loop do
      rows = page.pluck(:id, :content, :created_at, :content_attributes, :additional_attributes)
      rows.each do |id, text, at, attributes, extra|
        yield Turn.new(id, text, at, attributes, nil, Captain::Conversation::VisitorMeaning.refusal(extra))
      end
      break if rows.size < 50

      page = scope.where('messages.id < ?', rows.last.first)
    end
  end

  # A click is stored on our message, not as a message of the visitor. It counts under an offer to send an email, and whenever it was
  # decided to be a refusal.
  def clicked_offers
    buttons = public_messages.outgoing.where(content_type: :input_select, sender_type: 'Captain::Assistant').reorder(id: :desc).limit(20)
    buttons.filter_map do |message|
      next unless (answer = message.selected_option_text.presence)

      refused = Captain::Conversation::VisitorMeaning.refusal(message.additional_attributes, answer: answer)
      offer = message if offers_email?(message)
      Turn.new(message.id, answer, message.updated_at, {}, offer, refused) if offer || refused
    end
  end

  # A follow-up in other words takes the buttons of its question along.
  def offers_email?(message)
    return true if Captain::Leads::EmailOffer.asked?(message.content)

    message.widget_follow_up? &&
      Captain::Leads::EmailOffer.asked?(public_messages.where(id: ...message.id).reorder(id: :desc).pick(:content))
  end
end
