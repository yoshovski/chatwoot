# TODO: Wrap the schema lib under ai-agents
# So we can extend it as Agents::Schema
class Captain::ResponseSchema < RubyLLM::Schema
  # The handoff decision travels with the answer, like the [HANDOFF] marker in a
  # text reply, so a reply that promises a colleague can't skip the handoff.
  HANDOFF_REQUESTED_DESCRIPTION = 'True when this reply hands the conversation to a human colleague now, including whenever it tells ' \
                                  'the customer that a colleague or the team will continue, follow up, or confirm something. ' \
                                  'Also use the handoff tool when it is available, and say in the reply that a colleague will ' \
                                  'continue in this chat. False when no handoff is needed, or when you only ask whether the customer ' \
                                  'wants a human. Email follow-up intake and its contact form do not transfer the live chat: ' \
                                  'keep this false for request_lead_followup and a successful save_lead_details.'.freeze

  SEPARATE_PARTS_DESCRIPTION = 'Indexes of response parts (0 is the first) that must start a new message. List a part only when a ' \
                               'scenario step or instruction says to send it as a separate message; otherwise return an empty array.'.freeze

  WELCOME_DESCRIPTION = "Write this first: one short, warm welcome sentence in the customer's language, without their name " \
                        'unless you know it. It is sent before your answer. Never repeat it or greet again in response_parts.'.freeze

  RESPONSE_PARTS_DESCRIPTION = 'Ordered parts of the message to send to the user. Keep all customer-visible text within each part text field.'.freeze
  # Added when the schema has a welcome: the model writes fields in schema order and otherwise opens the answer
  # with the same greeting it then copies into welcome.
  RESPONSE_PARTS_AFTER_WELCOME = 'Start with the answer itself; the welcome is sent separately.'.freeze

  # Schema v2 (CAPTAIN_REPLY_SCHEMA_V2): the closing question travels in its own field instead of being found in the prose.
  FOLLOW_UP_KINDS = %w[clarification next_step qualification].freeze
  FOLLOW_UP_DESCRIPTION = 'The one short question this reply ends with, about one thing, kept out of response_parts. null when the ' \
                          'reply ends without a question, also when you could only ask whether they want to know more. After a ' \
                          'thanks it may ask once whether you can help with anything else.'.freeze
  FOLLOW_UP_KIND_DESCRIPTION = 'clarification: a detail that changes the answer. next_step: the next stage or option, or more help after a thanks. ' \
                               'qualification: an optional business qualification question (use case, scale, company or ' \
                               'country); not an offer of email follow-up or collecting name and email.'.freeze

  # The model decides in the same call whether silence after this reply deserves a follow-up, so no timer or rule has to
  # guess it later. It always writes one and says apart from that when it must not be sent: a missing text could mean both
  # "they said goodbye" and "I had nothing to add". The code keeps the limits: how often, who owns the chat and what must
  # never be said.
  IF_QUIET_WAITS = %w[shorter usual longer].freeze
  IF_QUIET_DESCRIPTION = 'What you would write next, by yourself, if the visitor stays on the page but does not answer this reply. ' \
                         'Always write it. Business rules and scenario steps about following up or waiting win over what stands ' \
                         'here. If you asked something, do not ask it again, also not in other words: show that you are still ' \
                         'there and offer help with answering it, for example "Still there? If you are not sure how many you need, tell me ' \
                         'the size of your field and I will work it out." If you gave steps to try, ask how it went, with wait longer. ' \
                         'Otherwise ask about one concrete thing you can do for them next.'.freeze
  IF_QUIET_SILENT_DESCRIPTION = 'True only when their last message does nothing but say thanks or goodbye, turns down more help or shows that ' \
                                'they are upset, or when a business rule or scenario step says not to message a visitor who went quiet, or ' \
                                'to wait longer than %<longer>d seconds: the text is then not sent. ' \
                                'False after every other message, also when you answered it in ' \
                                'full, and when the thanks came with a question or a detail you asked for.'.freeze
  IF_QUIET_TEXT_DESCRIPTION = "One or two short, friendly sentences in the customer's language that make sense on their own. No greeting, " \
                              'no "let me know", no sentence or question you already wrote, no price or other fact that is not in this reply.'.freeze
  IF_QUIET_WAIT_DESCRIPTION = 'How long to leave them in peace first. shorter (about %<shorter>d seconds): your question takes one word or one tap ' \
                              'to answer, such as a yes, a colour or a button. usual (about %<usual>d seconds): most replies. longer ' \
                              '(about %<longer>d seconds): they need time first, for example to measure something, look up a number, try some ' \
                              'steps or compare products, or a business rule or scenario step asks you to wait.'.freeze
  IF_QUIET_MAX_LENGTH = 200

  SHOW_CONTACT_FORM_DESCRIPTION = 'True when this reply asks for contact details, or when the team has to finish what the visitor wants, ' \
                                  'such as a quote, delivery to their country, an appointment or a fact you could not confirm. A form for ' \
                                  'name and email then appears right below the reply: do not list its fields or mention an earlier form. ' \
                                  'False when you answered the question yourself.'.freeze

  SUGGESTION_LABEL_MAX_LENGTH = 50
  SUGGESTION_MESSAGE_MAX_LENGTH = 120

  array :response_parts,
        description: RESPONSE_PARTS_DESCRIPTION,
        min_items: 1 do
    object do
      string :text, description: 'Customer-visible text without citation markers. Inline links must copy exact URLs from tool results.', min_length: 1
      array :citation_indexes,
            description: 'Source indexes of the tool results this text relies on. Use an empty array when none apply.' do
        integer minimum: 1
      end
    end
  end
  boolean :handoff_requested, description: HANDOFF_REQUESTED_DESCRIPTION

  SCHEMA_OPTIONS = %i[suggested_replies product_cards lead_capture separate_parts welcome follow_up contact_form if_quiet].freeze

  # Options (all false by default): suggested_replies, product_cards, lead_capture,
  # separate_parts (an instruction or scenario asks to send something as a separate message),
  # welcome (the first AI reply with the AI greeting on; a required field so the model can't skip it) and
  # follow_up (schema v2: the closing question as a field; replaces lead_qualification_question),
  # contact_form (a colleague is awaited and the visitor's email is missing) and
  # if_quiet (schema v2 on the website chat: the follow-up for a visitor who does not answer).
  # usual_wait: the seconds after which this agent usually follows up, so the model knows what its choice means.
  def self.for(max_suggested_replies: 3, usual_wait: nil, **options)
    flags = SCHEMA_OPTIONS.index_with { |key| options[key] == true }
    return self if flags.values.none?

    limit = (max_suggested_replies || 3).to_i.clamp(1, 5)
    @schema_cache ||= {}
    usual_wait ||= Captain::Behaviour::WIDGET_CHECK_IN_AWAITING_ANSWER_SECONDS
    @schema_cache[[limit, flags, usual_wait]] ||= build_schema(limit: limit, **flags, if_quiet: (usual_wait if flags[:if_quiet]))
  end

  # The welcome is declared first so the model writes it before the answer instead of copying the answer's opener.
  def self.build_schema(limit:, suggested_replies: false, product_cards: false, lead_capture: false, **shape)
    welcome = shape.delete(:welcome)
    extras = { suggestions: (limit if suggested_replies), product_cards: product_cards }.merge(shape.extract!(:contact_form, :if_quiet))
    RubyLLM::Schema.create do
      name 'CaptainResponse'
      string :welcome, description: Captain::ResponseSchema::WELCOME_DESCRIPTION, min_length: 1 if welcome
      array :response_parts, description: Captain::ResponseSchema.response_parts_description(welcome: welcome), min_items: 1 do
        object do
          string :text, min_length: 1,
                        description: 'Customer-visible text without citation markers. Inline links must copy exact URLs from tool results.'
          array :citation_indexes,
                description: 'Source indexes of the tool results this text relies on. Use an empty array when none apply.' do
            integer minimum: 1
          end
        end
      end
      boolean :handoff_requested, description: Captain::ResponseSchema::HANDOFF_REQUESTED_DESCRIPTION
      Captain::ResponseSchema.define_reply_shape(self, lead_capture: lead_capture, **shape)
      Captain::ResponseSchema.define_extras(self, **extras)
    end
  end

  # What follows the answer. if_quiet comes last: the model writes it knowing the whole reply.
  def self.define_extras(builder, suggestions:, product_cards:, contact_form: false, if_quiet: nil)
    define_suggested_replies(builder, suggestions) if suggestions
    define_product_handles(builder) if product_cards
    builder.boolean :show_contact_form, description: SHOW_CONTACT_FORM_DESCRIPTION if contact_form
    define_if_quiet(builder, if_quiet) if if_quiet
  end

  def self.response_parts_description(welcome: false)
    welcome ? "#{RESPONSE_PARTS_DESCRIPTION} #{RESPONSE_PARTS_AFTER_WELCOME}" : RESPONSE_PARTS_DESCRIPTION
  end

  # On when CAPTAIN_REPLY_SCHEMA_V2 is 'on'; CAPTAIN_REPLY_SCHEMA_V2_ACCOUNT_IDS, when set, limits it to (and turns it on
  # for) those accounts, as CAPTAIN_INTENT_ROUTING_ACCOUNT_IDS does for routing. Off by default.
  def self.v2?(account_id)
    accounts = ENV.fetch('CAPTAIN_REPLY_SCHEMA_V2_ACCOUNT_IDS', '').split(',').map(&:strip).reject(&:empty?)
    return accounts.include?(account_id.to_s) if accounts.any?

    ENV.fetch('CAPTAIN_REPLY_SCHEMA_V2', 'off') == 'on'
  end

  def self.define_reply_shape(builder, lead_capture:, separate_parts: false, follow_up: false)
    if separate_parts
      builder.array :separate_parts, description: SEPARATE_PARTS_DESCRIPTION do
        integer minimum: 1
      end
    end
    return define_follow_up(builder) if follow_up

    define_lead_question(builder) if lead_capture
  end

  # Nullable rather than left out, so strict structured output still accepts it.
  def self.define_follow_up(builder)
    builder.optional :follow_up, description: FOLLOW_UP_DESCRIPTION do
      object do
        string :text, description: 'The question, in the customer\'s language.', min_length: 1
        string :kind, enum: Captain::ResponseSchema::FOLLOW_UP_KINDS, description: Captain::ResponseSchema::FOLLOW_UP_KIND_DESCRIPTION
      end
    end
  end

  def self.define_if_quiet(builder, usual_wait)
    seconds = IF_QUIET_WAITS.to_h { |wait| [wait.to_sym, Captain::Reply::Nudge.delay_seconds(usual_wait, wait)] }
    silent, wait = [IF_QUIET_SILENT_DESCRIPTION, IF_QUIET_WAIT_DESCRIPTION].map { |text| format(text, **seconds) }
    builder.object :if_quiet, description: IF_QUIET_DESCRIPTION do
      boolean :stay_silent, description: silent
      string :text, description: Captain::ResponseSchema::IF_QUIET_TEXT_DESCRIPTION, min_length: 1
      string :wait, enum: Captain::ResponseSchema::IF_QUIET_WAITS, description: wait
    end
  end

  def self.define_lead_question(builder)
    builder.boolean :lead_qualification_question,
                    description: 'True only if this reply asks an optional business qualification question: use case, scale, company or country. ' \
                                 'False for an offer of email follow-up, collecting name/email after consent, or answering a customer question.'
  end

  def self.build_schema_with_suggestions(limit)
    build_schema(suggested_replies: true, limit: limit, product_cards: false)
  end

  def self.define_suggested_replies(builder, limit)
    builder.array :suggested_replies,
                  description: "Up to #{limit} relevant next steps or answers to your closing question, rendered as buttons. " \
                               'Include them with linked or illustrated answers too. Empty only for human handoff, frustration, ' \
                               'quote detail collection, required free-text input, or no supported next step.',
                  max_items: limit do
      object do
        string :label, description: 'Button text: 2 to 4 words.', max_length: SUGGESTION_LABEL_MAX_LENGTH
        string :message,
               description: "What the customer sends when clicking: the full question or request in the customer's voice and language, " \
                            'with specifics such as the order number or model.',
               max_length: SUGGESTION_MESSAGE_MAX_LENGTH
      end
    end
  end

  def self.define_product_handles(builder)
    builder.array :product_handles,
                  description: 'Up to 5 product handles to display as product cards, ordered best fit first. ' \
                               'Include only products returned by product or knowledge tools in this turn. Empty array if none apply.',
                  max_items: 5 do
      string
    end
  end
end
