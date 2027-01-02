# What a simulated chat really did, read from its records before they are rolled back, and the fixed checks on it.
class Captain::Evals::ChatFacts
  EXPECTATIONS = %w[handoff email contact_forms follow_ups contact_saved answers_all reply_language fallbacks].freeze
  # Every chat, unless the case expects something else: each message gets an answer, the visitor's limits hold, and our own check of
  # a reply never had to replace it by "please rephrase".
  DEFAULTS = { 'answers_all' => true, 'contact_forms' => { 'max' => 3 }, 'follow_ups' => { 'max' => 3 }, 'fallbacks' => 0 }.freeze

  attr_reader :handoff, :email, :contact_forms, :follow_ups, :contact_saved, :unanswered, :reply_language, :fallbacks

  def initialize(conversation, assistant, unanswered:)
    replies = conversation.messages.outgoing.where(private: false, sender: assistant).reorder(:id).to_a
    @handoff = conversation.open?
    @email = Captain::Leads::ContactPermission.new(conversation).decision.to_s
    @contact_saved = conversation.contact.reload.email.present?
    @unanswered = unanswered
    count(replies, I18n.available_locales.map { |locale| Captain::ReplyPolicy.new(assistant).fallback(locale) })
    @reply_language = detect(replies)
  end

  def checks(expected)
    DEFAULTS.merge(expected).map do |name, wanted|
      actual = public_send(name)
      { name: name, pass: matches?(actual, wanted), required: true, detail: "expected #{describe(wanted)}, got #{describe(actual)}" }
    end
  end

  def answers_all = unanswered.empty?

  # For the grader, which sees only the chat.
  def to_s
    [
      if handoff
        'The chat was passed to the team. The team knows about it and is offline right now, so a colleague writes here later. Telling the ' \
          'customer so is true.'
      else
        'No colleague was called. The team is offline right now.'
      end,
      { 'declined' => 'The customer refused to be contacted by email.', 'email' => 'The customer allowed the team to send an email.' }[email],
      contact_saved ? 'The team has the email address of the customer.' : 'The team has no email address of the customer.',
      'No refund, order change, booking or email was made.',
      ("These messages got no answer: #{unanswered.join(' | ')}" if unanswered.any?)
    ].compact.join("\n")
  end

  def to_h
    { handoff: handoff, email: email, contact_forms: contact_forms, follow_ups: follow_ups, contact_saved: contact_saved,
      unanswered: unanswered, reply_language: reply_language, fallbacks: fallbacks }
  end

  private

  def count(replies, fallback_texts)
    @contact_forms = replies.count(&:form?)
    @follow_ups = replies.count(&:widget_follow_up?)
    @fallbacks = replies.count { |message| fallback_texts.include?(message.content) }
  end

  def matches?(actual, wanted)
    return actual.between?(wanted.fetch('min', 0), wanted.fetch('max', Float::INFINITY)) if wanted.is_a?(Hash)

    actual == wanted
  end

  def describe(value) = value.is_a?(Hash) ? value.map { |key, number| "#{key} #{number}" }.join(', ') : value.inspect

  # The language of everything after the first reply together, which is long enough to be recognised.
  def detect(replies)
    text = replies.reject { |message| message.form? || message.cards? }.drop(1).pluck(:content).join(' ')
    result = CLD3::NNetLanguageIdentifier.new(0, 2000).find_language(text) if text.present?
    result.language.to_s.split('-').first if result&.reliable?
  end
end
