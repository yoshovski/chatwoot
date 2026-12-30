# Whether the assistant's closing question offers to email this visitor, and what the answer to it means. The question has to say
# that we send something: "Can you see our email in your spam folder?" also gets a yes, but permits nothing.
module Captain::Leads::EmailOffer
  EMAIL = /e-?mail|\bmails?\b|correo|courriel/i
  TEAM = /(?:we|i|us|me|a colleague|(?:(?:someone|somebody|a colleague) (?:from|on|in) )?(?:our|the|my)(?: \p{L}+)? team)/i
  THING = Regexp.union(
    /(?:it|this|that|them)/i,
    /(?:\p{L}+ ){0,2}(?:quote|offer|details?|info(?:rmation)?|summary|copy|links?|list|comparison|guide|proposal|estimate)/i
  )
  OFFER = Regexp.union(
    /\b(?:shall|should|may|can|could|(?:ok|okay|alright|all right|fine) if) #{TEAM} (?:(?:also|then|just) )?(?:e-?mails?|sends?)\b/i,
    /\b(?:would you like|do you want|want) #{TEAM} to (?:e-?mail|send)\b/i,
    /\b(?:would you like|do you want|want)(?: to (?:receive|get|have))? #{THING}\b.{0,40}\b(?:by|via) e-?mail\b/i,
    /\b(?:podemos|puedo|puede (?:nuestro|el) equipo) (?:enviar|mandar|escribir)\p{L}*/i,
    /\b(?:quier\p{L}*|gustaría|parece bien) (?:que .{0,30}\b(?:env[ií]\p{L}*|mand\p{L}*|escrib\p{L}*)|recibir\b)/i,
    /\b(?:possiamo|posso|può il nostro team) (?:inviar|mandar|scriver)\p{L}*/i,
    /\b(?:vuo[il]\p{L}*|vorr\p{L}*|(?:ti|le) va|andrebbe) (?:che .{0,30}\b(?:invi|mand|scriv)\p{L}*|(?:di )?ricevere\b)/i,
    /\b(?:sollen|dürfen|können) wir\b.{0,80}\b(?:zu)?(?:schicken|senden|mailen|schreiben)\b/i,
    /\b(?:(?:soll|darf|kann) ich|(?:soll|darf|kann) (?:unser|das) team)\b.{0,80}\b(?:zu)?(?:schicken|senden|mailen|schreiben)\b/i,
    /\b(?:möcht|woll|will)\p{L}* (?:sie|du|ihr)\b.{0,60}\b(?:erhalten|bekommen)\b/i,
    /\b(?:pouvons-nous|puis-je|peut-on|notre équipe peut(?:-elle)?)\b.{0,20}\b(?:envoy|écri|transmett)\p{L}*/i,
    /\b(?:souhait|voul|veu|aimer)\p{L}*(?:-(?:vous|tu))? (?:que .{0,30}\b(?:envo|écri|transmett)\p{L}*|recevoir\b)/i,
    /\b(?:podemos|posso|nossa equipe pode) (?:(?:te|lhe) )?(?:envi|mand|escrev)\p{L}*/i,
    /\b(?:quer|queres|gostaria|gostarias) (?:que .{0,30}\b(?:envi|mand|escrev)\p{L}*|(?:de )?receber\b)/i,
    /\b(?:mogen|zullen|kunnen) (?:we|wij)\b.{0,80}\b(?:toe|ver|op)?(?:sturen|mailen|schrijven)\b/i,
    /\b(?:mag|zal|kan) (?:ik|ons team|het team)\b.{0,80}\b(?:toe|ver|op)?(?:sturen|e-?mailen|mailen|schrijven)\b/i,
    /\bwil(?:t|len)? (?:je|u|jij|jullie) dat (?:we|wij|ik|ons team)\b.{0,60}\b(?:sturen|stuurt?|mailen|mailt?)\b/i,
    /\bwil(?:t|len)? (?:je|u|jij|jullie)\b.{0,60}\b(?:ontvangen|krijgen)\b/i
  )
  # "Shall we email it, or do you want it here?" cannot be answered with yes.
  ALTERNATIVE = /\b(?:or|oder|ou)\b/i

  YES_WORD = Regexp.union(
    /(?:yes|yeah|yep|sure|ok(?:ay)?|of course|absolutely)/i,
    /(?:sí|si|claro(?: que sí)?|por supuesto|vale|sì|certo|va bene|volentieri|sim|com certeza)/i,
    /(?:ja|gerne?|klar|natürlich|graag|prima|is goed|oui|d['’]accord|bien sûr|volontiers)/i
  )
  POLITE = Regexp.union(
    /(?:please(?: do)?|sure|thanks|thank you|go ahead|do (?:it|that)|of course|sounds good|that works)/i,
    /(?:e-?mail me(?: (?:it|that|(?:the|an?|your) \p{L}+))?|send (?:it|me the \p{L}+)(?: over)?)/i,
    /(?:por favor|gracias|per favore|grazie|obrigad[oa]|s['’]il (?:vous|te) pla[iî]t|merci|avec plaisir)/i,
    /(?:bitte|sehr gerne?|gerne?|danke|graag|dank je|alstublieft)/i
  )
  YES = /\A#{YES_WORD}(?:[,.!\s]+#{POLITE})*[.!\s]*\z/
  YES_BUTTON = /\A(?:#{YES_WORD}\b|(?:please )?e-?mail me\b)/i
  NO = /\A(?:no|nope|nein|non|nee|não)(?:[,.!\s]+(?:thanks|thank you|gracias|grazie|danke|merci|obrigad[oa]|bedankt|dank je))?[.!\s]*\z/i
  BUT = /\b(?:but|pero|ma|aber|mais|mas|maar)\b/i

  def self.asked?(text)
    question = Captain::Reply::Question.last(text)
    question.match?(EMAIL) && question.match?(OFFER) && !question.match?(ALTERNATIVE)
  end

  # A typed answer must be nothing but a yes. The words of a button are ours ("Yes, email me the offer"), so its first word decides.
  def self.accepted?(answer, button: false)
    button ? answer.match?(YES_BUTTON) && !answer.match?(BUT) : answer.match?(YES)
  end

  def self.refused?(answer) = answer.match?(NO)
end
