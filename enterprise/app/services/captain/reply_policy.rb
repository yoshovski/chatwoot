# Typed restrictions are enforced independently of the style and free-text prompt.
class Captain::ReplyPolicy
  MONEY = /(?:\p{Sc}\s*\d[\d.,]*|\d[\d.,]*\s*(?:\p{Sc}|USD|EUR|GBP|dollars?|euros?|pounds?)|(?:USD|EUR|GBP)\s*\d[\d.,]*)/i
  LINK = %r{(?:https?://|www\.)\S+}i
  STOCK = Regexp.union(
    /\b(?:in stock|out of stock|sold out|backordered|available (?:now|for purchase)|only \d+ left)\b/i,
    /\b(?:agotad[oa]s?|en stock|sin existencias|en existencia|disponibles? ahora)\b/i,
    /\b(?:auf lager|ausverkauft|vorrätig|sofort lieferbar|nicht lieferbar|esaurit[oaie]|in magazzino|disponibile subito)\b/i
  )
  # The agent says it did something itself.
  OWN_ACTION = Regexp.union(
    /\b(?:i|we)(?:['’]ve| have)?(?: just| already)?\s+(?:sent|emailed|refunded|booked|scheduled|charged|cancell?ed|processed)\b/i,
    /\b(?:he|hemos) (?:enviado|reembolsado|reservado|cancelado|cobrado)\b/i,
    /\b(?:ho|abbiamo) (?:inviato|rimborsato|prenotato|annullato|addebitato)\b/i,
    /\b(?:ich habe|wir haben)\b[^.!?\n]{0,70}\b(?:geschickt|gebucht|erstattet|storniert|gesendet)\b/i,
    /\b(?:j['’]ai|je (?:vous|t['’]|l['’]|les?) ?ai|nous (?:vous |les? |l['’])?avons) (?:bien |déjà )?(?:envoyé|remboursé|réservé|annulé|débité)/i,
    /\b(?:enviei|reembolsei|reservei|cancelei|agendei)\b/i,
    /\b(?:ik heb|wij hebben|we hebben)\b[^.!?\n]{0,70}\b(?:gestuurd|verzonden|geboekt|terugbetaald|geannuleerd)\b/i
  )
  # Something is said to have happened, whoever did it.
  COMPLETED = Regexp.union(
    /\b(?:reembolso|pago|pedido|correo|cita) (?:ha sido |fue |está )?(?:enviad[oa]|confirmad[oa]|procesad[oa]|cancelad[oa])\b/i,
    /\b(?:rimborso|pagamento|ordine|prenotazione) (?:è (?:stat[oa] )?)?(?:effettuat[oa]|inviat[oa]|annullat[oa]|confermat[oa])\b/i,
    /\b(?:zahlung|termin|erstattung|buchung|e-mail) (?:wurde |ist )?(?:bestätigt|erstattet|gesendet|storniert)\b/i,
    /\b(?:refund|payment|appointment|email|booking)\s+(?:(?:has been|was|is)\s+)?(?:processed|confirmed|sent|issued|scheduled|completed)\b/i,
    # "Le remboursement est effectué sur votre carte" explains a rule; "votre remboursement est effectué" is about this visitor.
    /\b(?:remboursement|paiement|commande|rendez-vous) a été (?:bien |déjà )?(?:effectué|envoyé|confirmé|annulé)e?s?(?!\p{L})/i,
    /\b(?:votre|ton|ta) (?:remboursement|paiement|commande|rendez-vous) est (?:bien |déjà )?(?:effectué|envoyé|confirmé|annulé)e?s?(?!\p{L})/i,
    /\b(?:reembolso|pagamento|pedido|agendamento) (?:foi|está) (?:já )?(?:processado|enviado|confirmado|cancelado)\b/i,
    /\b(?:terugbetaling|betaling|bestelling|afspraak) (?:is|werd) (?:al )?(?:verwerkt|verzonden|bevestigd|geannuleerd)\b/i
  )
  # "We ship once your payment is confirmed" states a rule, not that the payment was confirmed. The condition has to stand
  # right before it: "If you look at your bank, your refund was issued" is still a claim.
  CONDITION = Regexp.union(
    /\b(?:once|when|whenever|after|if|until|unless|before|as soon as)\b/i,
    /\b(?:una vez|cuando|después de|si|hasta que|en cuanto|tan pronto como)\b/i,
    /\b(?:quando|dopo che|se (?:il|la|l['’])|una volta|finché|non appena)/i,
    /\b(?:sobald|wenn|nachdem|falls|bis)\b/i,
    /\b(?:une fois que|quand|lorsque|après que|dès que|si|quando|depois que|assim que|se|zodra|wanneer|nadat|als|totdat)\b/i
  )
  RIGHT_AFTER_CONDITION = /#{CONDITION}(?: (?!and\b|y\b|e\b|und\b|et\b|en\b)[\p{L}'’]+){0,2} \z/
  # "Once we've sent your parcel, you get a link" has not happened yet. "After" and "when" can tell what did happen.
  NOT_YET = Regexp.union(
    /\b(?:once|if|unless|until|as soon as|una vez que|si|en cuanto|una volta che|se|non appena) \z/i,
    /\b(?:sobald|wenn|falls|dès que|une fois que|assim que|zodra|als) \z/i
  )
  # "The refund is sent within 5 days after the item arrives" is a rule too. Only in the present tense, and only when the term
  # or condition belongs to that verb: "Your refund is confirmed and arrives within 5 days" is still a claim. So is anything
  # confirmed or scheduled: "Your appointment is scheduled for Monday unless you tell us otherwise".
  PRESENT = /\b(?:is|está|è|est|ist)\b/i
  STATE = /(?:confirm|schedul|bestätig|conferma|bevestig)/i
  TERM = Regexp.union(
    /\b(?:within|entro|innerhalb|binnen|sous|dentro)\b/i,
    /\b(?:once|when|whenever|as soon as|if|after (?:the|we|you|your|it|they|our)|una vez|cuando|en cuanto|tan pronto como|quando|dopo che)\b/i,
    /\b(?:una volta|non appena|sobald|wenn|nachdem|falls|une fois que|lorsque|après que|dès que|depois que|assim que|zodra|wanneer|nadat)\b/i
  )
  WITH_TERM = /\A(?:(?!\b(?:and|y|e|und|et|en)\b|\s-\s)[^.!?,;:()–—\n]){0,120}?#{TERM}/i
  LEAD = Regexp.union(
    /\b(?:saved|recorded|registered) (?:your|the) (?:details|request|inquiry|contact|lead)\b/i,
    /\b(?:guardado|registrado) (?:tus|sus) datos\b|\b(?:salvato|registrato) (?:i tuoi|i suoi) dati\b/i,
    /\b(?:deine|ihre) (?:daten|anfrage) (?:gespeichert|erfasst)\b/i
  )
  REQUEST = Regexp.union(
    /(?:(?:speak|talk|connect me|transfer me|chat) (?:to|with)|i (?:need|want)|hablar con|parlare con|mit)/i,
    /(?:parler (?:à|avec)|falar com|(?:spreken|praten) met)/i
  )
  PERSON = Regexp.union(
    # "I need agent pricing" is a question about a product, not a request for a person.
    /(?:real person|human|(?:live |human )?agent(?! (?:pricing|prices?|plans?|seats?|accounts?|software)\b)|representative)/i,
    /(?:persona|agente|operatore|menschen|mitarbeiter(?:in)?)/i,
    /(?:humain|personne|conseill(?:er|ère)|humano|pessoa|atendente|(?<=een )mens|persoon|medewerker)/i
  )
  HUMAN = Regexp.union(
    /\A(?:please )?(?:human(?: agent)?|live agent|real person|agent|persona|operatore|mitarbeiter)(?: please)?[.!?]*\z/i,
    /\b(?:get me|let me speak to|let me talk to|put me through to|i would like|i'd like)\s+(?:a |an )?#{PERSON}\b/i,
    /\b(?:quiero|necesito|prefiero|voglio|vorrei)\s+(?:un |una )?#{PERSON}\b/i,
    /\b(?:bitte (?:einen? )?|ich möchte (?:einen? )?)(?:mitarbeiter(?:in)?|menschen)\b/i,
    /\b(?:je (?:veux|voudrais)|j['’]ai besoin d['’]|quero|preciso de|ik wil(?: met)?)\s*(?:une? |uma? |een )?#{PERSON}\b/i,
    /\b(?:pásame con|passami|ponme con)\s+(?:un |una )?#{PERSON}\b/i,
    /\b#{REQUEST}\s+(?:(?:a|an|un|una|einem|einer|une|um|uma|een)\s+)?#{PERSON}\b/i
  )
  NEGATION = /\b(?:do not|don['’]t|no|non|nicht|kein(?:e|en)?|never|sin|senza|without|ohne|pas|sans|não|sem|niet|geen|zonder)\b/i
  CLAUSE = /[.!?;,\n]+|\b(?:but|pero|ma|aber|mais|mas|maar)\b/i
  SWITCHES = %w[hide_prices hide_stock hide_links never_initiate].freeze

  def self.valid?(rules)
    return false unless rules.is_a?(Hash) && (rules.keys - SWITCHES - %w[transfer_phrases scenario_steps]).empty?
    return false unless rules.slice(*SWITCHES).values.all? { |flag| [true, false].include?(flag) }

    Captain::Conversation::ScenarioProgress.valid?(rules.fetch('scenario_steps', [])) && valid_phrases?(rules.fetch('transfer_phrases', []))
  end

  def self.valid_phrases?(phrases)
    phrases.is_a?(Array) && phrases.length <= 20 && phrases.all? { |phrase| phrase.is_a?(String) && phrase.strip.length.between?(3, 120) }
  end

  def initialize(assistant)
    @assistant = assistant
    @rules = assistant.config.to_h.fetch('reply_policy', {})
  end

  # person: whether the visitor asks for a person, when Captain::Conversation::VisitorMeaning decided it.
  def priority_reason(text, person: nil)
    return 'customer_request' if person.nil? ? names_a_person?(text) : person

    'policy_restriction' if restricted?(text)
  end

  # A topic the business keeps for its team. The prompt doesn't know these phrases, so no answer may be generated for them.
  def restricted?(text)
    text = text.to_s.squish.downcase
    Array(@rules['transfer_phrases']).any? { |phrase| text.include?(phrase.strip.downcase) }
  end

  # Off means no optional question and no message to a quiet visitor at all.
  def optional? = @assistant.config['follow_up_questions'] != false && !@rules['never_initiate']
  def hide_stock? = @rules['hide_stock'] || @assistant.config['hide_stock'] == true
  def hide_links? = @rules['hide_links'] == true
  def hide_prices? = @rules['hide_prices'] == true

  def button_limit
    @assistant.suggested_replies? ? [@assistant.max_suggested_replies, Captain::Conversation::CheckInService::WIDGET_MAX_SUGGESTIONS].min : 0
  end

  def instruction
    rules = []
    rules << 'Do not disclose prices or monetary amounts.' if hide_prices?
    rules << 'Do not disclose inventory or availability.' if hide_stock?
    rules << 'Do not provide links.' if hide_links?
    rules << 'Do not offer optional follow-ups.' unless optional?
    rules.join(' ')
  end

  def redact(text)
    text = text.gsub(MONEY, '[withheld]') if hide_prices?
    text = text.gsub(LINK, '[withheld]') if hide_links?
    hide_stock? ? text.gsub(STOCK, '[withheld]') : text
  end

  # false_claim: whether the text claims something that did not happen, when Captain::Reply::ClaimCheck decided it.
  def unsafe?(text, captured: false, false_claim: nil)
    text = text.to_s
    false_claim = claims_action?(text) || (!captured && text.match?(LEAD)) if false_claim.nil?
    false_claim || redact(text) != text
  end

  def fallback(locale = nil)
    Captain::Conversation::CustomerLocale.translate('captain.reply_languages.retry', locale: locale || @assistant.account.locale,
                                                                                     assistant: @assistant)
  end

  def enforce!(response, state)
    drop_optional!(response) unless optional?
    content = response.slice('response', 'welcome', 'response_parts', 'follow_up').to_json
    return response unless unsafe?(content, **facts(response, state))

    Rails.logger.warn "[Captain][ReplyPolicy] replaced_reply assistant_id=#{@assistant.id}"
    text = fallback(state&.dig(Captain::Conversation::CustomerLocale::STATE_KEY))
    response.except!(Captain::Conversation::ScenarioProgress::KEY, 'welcome', 'follow_up', 'if_quiet', 'product_handles',
                     'reasoning', 'separate_parts', 'show_contact_form')
    response.merge!('response' => text, 'response_parts' => [{ 'text' => text, 'citation_indexes' => [] }], 'suggested_replies' => [],
                    'reply_replaced' => true, Captain::Reply::ClaimCheck::KEY => false)
  end

  # payloads: the messages of a reply that was enforced before.
  def deliverable?(payloads, response, state)
    payloads.none? { |payload| unsafe?(payload.slice(:content, :content_attributes).to_json, **facts(response, state)) }
  end

  private

  def facts(response, state)
    { captured: state&.dig(:lead_summary_saved_this_run) == true, false_claim: response&.dig(Captain::Reply::ClaimCheck::KEY) }
  end

  def names_a_person?(text)
    text.to_s.split(CLAUSE).map(&:squish).any? { |part| part.match?(HUMAN) && !part.match?(NEGATION) }
  end

  def claims_action?(text)
    # The reply is checked as JSON, where a line break is written as a backslash and an n.
    text = text.gsub('\\n', "\n")
    claims(text, OWN_ACTION).any? { |claim| !claim.pre_match.match?(NOT_YET) } ||
      claims(text, COMPLETED).any? { |claim| !claim.pre_match.match?(RIGHT_AFTER_CONDITION) && !rule_with_term?(claim) }
  end

  def claims(text, pattern) = text.to_enum(:scan, pattern).map { Regexp.last_match }

  def rule_with_term?(claim)
    claim[0].match?(PRESENT) && !claim[0].match?(STATE) && claim.post_match.match?(WITH_TERM)
  end

  def drop_optional!(response)
    return unless response['follow_up'].is_a?(Hash) && response['follow_up']['kind'] == 'next_step'

    question = response.delete('follow_up')['text']
    parts = response['response_parts']
    return unless question.present? && parts.is_a?(Array) && parts.last.is_a?(Hash)

    parts.pop if parts.last['text'] == question
  end
end
