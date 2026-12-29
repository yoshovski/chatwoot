# Business interest, a submitted lead and permission to send a template are separate facts.
# Only a direct visitor request can authorize email. A form authorizes its own inquiry only.
class Captain::Leads::ContactPermission
  REFUSAL = Regexp.union(
    /\A(?:please )?(?:stop|unsubscribe|basta|parar|detener|stopp|abmelden)(?: please)?[.!]?\z/i,
    /\b(?:no further (?:messages|e-?mails?)|stop (?:messaging|writing|sending)|don['’]t (?:message|write) me)\b/i,
    /\b(?:no más (?:mensajes|correos)|no me mandes|no me llames|no quiero recibir|no envíes|solo aquí)\b/i,
    /\b(?:non mandarmi|non chiamarmi|non voglio ricevere|solo (?:qui|in chat)|keine weiteren|nicht mehr (?:schreiben|anrufen))\b/i,
    /\b(?:do not|don't|don’t|never|stop|no more|no)\s+(?:send|contact|e-?mail|call|follow[ -]?up)/i,
    /\b(?:chat only|only (?:here|in chat)|keep (?:it|this) in chat|unsubscribe|no thanks|no thank you)\b/i,
    /\b(?:no me (?:contact|escrib|enví)|no quiero (?:corre|email)|solo (?:por |en )?chat|non (?:scriv|contatt|inviar)|niente email)/i,
    /\b(?:keine? e-?mails?|nicht (?:kontaktieren|anschreiben)|nur (?:hier|im chat))\b/i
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

    each_visitor_turn do |id, text, at, attributes|
      remember_latest(text, attributes)
      text = text.to_s.squish
      return :declined if text.match?(REFUSAL)
      next unless text.match?(/\A#{REQUEST}[.!]?\z/o) && !attributes['deleted']

      return :unknown if at < 24.hours.ago

      @request_id = id
      return :email
    end
    :unknown
  end

  private

  def remember_latest(text, attributes)
    return if @latest_visitor_text || attributes['deleted']

    @latest_visitor_text = text.to_s
  end

  # Read newest first. A short chat needs a single query, while an older refusal
  # must still be found when a long conversation has no newer explicit decision.
  def each_visitor_turn
    messages = @conversation.messages.incoming.where(sender_type: 'Contact', sender_id: @conversation.contact_id, private: false,
                                                     account_id: @conversation.account_id, inbox_id: @conversation.inbox_id)
    scope = messages.reorder(id: :desc).limit(50)
    page = scope
    loop do
      rows = page.pluck(:id, :content, :created_at, :content_attributes)
      rows.each { |row| yield(*row) }
      break if rows.size < 50

      page = scope.where('messages.id < ?', rows.last.first)
    end
  end
end
