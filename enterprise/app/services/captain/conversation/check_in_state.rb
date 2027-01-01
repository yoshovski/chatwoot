# Check-in facts derived from the conversation's messages; nothing is stored on the conversation.
class Captain::Conversation::CheckInState
  ATTRIBUTE_KEY = 'captain_initiated'.freeze
  CHECK_IN = 'check_in'.freeze
  LEAD_OFFER = 'lead_offer'.freeze
  # Shown in the open widget moments after a reply. The check-ins and lead offers of the sweep, half an hour later, don't count it.
  WIDGET_FOLLOW_UP = 'widget_follow_up'.freeze
  # Set on a check-in sent instead of a lead offer because follow-up wasn't appropriate (for example the visitor declined).
  LEAD_OFFER_SKIPPED_KEY = 'lead_offer_skipped'.freeze
  # The scenario behind a message that carries no agent name, such as a handoff reply.
  SCENARIO_KEY = 'captain_scenario_agent'.freeze

  def initialize(conversation:, assistant:)
    @conversation = conversation
    @assistant = assistant
  end

  def last_public_message
    public_messages.reorder(id: :desc).first
  end

  # The visitor wrote and the agent spoke last, so a check-in fits. A visitor's or colleague's message is never followed
  # by one, and neither is an opener the visitor never answered.
  def assistant_spoke_last?
    message = last_public_message
    message.present? && message.outgoing? && message.sender == @assistant && public_messages.incoming.exists?
  end

  # Returns true if the agent's outgoing messages in the current quiet period asked a question
  # or offered options that the customer hasn't answered yet.
  def awaiting_customer_answer?
    recent = recent_quiet_period_agent_messages
    return false if recent.empty?

    recent.any? { |msg| message_awaits_answer?(msg) }
  end

  def checked_in_this_quiet_period?
    initiated = initiated_messages
    last_incoming_id = public_messages.incoming.maximum(:id)
    initiated = initiated.where('messages.id > ?', last_incoming_id) if last_incoming_id
    initiated.exists?
  end

  # The latest public message is a check-in or lead offer the visitor hasn't answered. After a complete answer a widget
  # follow-up is one too; after a question of the assistant that question is still open.
  def unanswered_check_in?
    message = last_public_message
    return false unless message&.outgoing?

    initiated = message.additional_attributes.to_h[ATTRIBUTE_KEY]
    initiated == WIDGET_FOLLOW_UP ? !awaiting_customer_answer? : initiated.present?
  end

  def lead_offer_sent?
    initiated_messages.exists?(['messages.additional_attributes @> ?', { ATTRIBUTE_KEY => LEAD_OFFER }.to_json])
  end

  # A business prospect whose lead wasn't captured or offered yet: the first check-in becomes a lead offer and
  # resolution waits for it. The agent judged it a business evaluation when it asked a qualification question.
  def lead_guard?
    return false unless @assistant.leads_enabled?
    return false unless qualification_question_asked?
    return false if lead_offer_closed?
    return false if Captain::Leads::CaptureState.new(@assistant, @conversation).captured?
    return false if Captain::Leads::FollowupFormService.new(@assistant, @conversation).pending?

    !handed_off?
  end

  # The last public messages as chat roles, oldest first, for the check-in and lead offer prompts.
  def recent_history(limit = Captain::Behaviour::CHECK_IN_HISTORY_MESSAGES)
    history = Captain::Conversation::MessageHistoryBuilderService.new(conversation: @conversation).perform
    history.reject! { |entry| entry[:content] == Captain::Conversation::MessageHistoryBuilderService::RESOLUTION_MARKER }
    history.last(limit).map { |entry| { role: entry[:role], content: plain_text(entry[:content]) } }
  end

  # Who is writing, for the prompts that have no agent prompt around them.
  def voice
    lines = ["You write for #{@assistant.product_name.presence || @assistant.name}. #{@assistant.description}".squish]
    lines << "Tone: #{@assistant.tone_instruction}" if @assistant.tone_instruction.present?
    lines.join("\n")
  end

  # What the business says for this visitor. A rule for one customer group counts only there, as in every reply.
  def business_rules
    @business_rules ||= begin
      own = Captain::SegmentRules.new(@assistant, @conversation.contact)
                                 .apply({ response_guidelines: @assistant.response_guidelines, guardrails: @assistant.guardrails })
      [*own[:response_guidelines], *own[:guardrails], scenario_rule].map { |rule| rule.to_s.squish }.compact_blank
    end
  end

  # For a message the assistant starts by itself. The business may not want one, or not yet.
  def initiative_rules
    return if business_rules.empty?

    "#{rules_list}\nYour last message was #{quiet_time} ago. If a rule says not to write to a visitor who went quiet, or to wait longer " \
      'than that, set stay_silent to true.'
  end

  def rules_list = ['Business rules, which you always follow:', *business_rules.map { |rule| "- #{rule}" }].join("\n")

  private

  # The scenario that wrote the last reply may say when to write again.
  def scenario_rule
    replies = public_messages.outgoing.where(sender: @assistant).where.not(content_type: :form).reorder(id: :desc).limit(5)
    name = replies.filter_map { |reply| reply.additional_attributes.to_h.values_at(SCENARIO_KEY, 'agent_name').compact.first }.first
    scenario = @assistant.scenarios.enabled.find { |item| item.handoff_key == name } if name.present?
    "This chat follows these steps. Look only for what they say about writing again or waiting: #{scenario.instruction}" if scenario
  end

  def quiet_time
    seconds = (Time.current - (last_public_message&.created_at || Time.current)).round
    seconds < 120 ? "#{seconds} seconds" : "#{seconds / 60} minutes"
  end

  def public_messages
    @conversation.messages.where(message_type: [:incoming, :outgoing], private: false)
  end

  def plain_text(content)
    return content if content.is_a?(String)

    # A message with only an attachment carries an instruction for the reply model, which the visitor never wrote.
    parts = content.reject { |part| part[:text] == Captain::OpenAiMessageBuilderService::ATTACHMENT_PROMPT }
    parts.map { |part| part[:type] == 'text' ? part[:text] : '[Attachment]' }.join(' ')
  end

  def initiated_messages
    @conversation.messages.outgoing.where(sender: @assistant).where('messages.additional_attributes ? :key', key: ATTRIBUTE_KEY)
                 .where.not('messages.additional_attributes @> ?', { ATTRIBUTE_KEY => WIDGET_FOLLOW_UP }.to_json)
  end

  def lead_offer_closed?
    lead_offer_sent? || lead_offer_skipped? || Captain::Leads::ContactPermission.new(@conversation).declined?
  end

  def lead_offer_skipped?
    initiated_messages.exists?(['messages.additional_attributes @> ?', { LEAD_OFFER_SKIPPED_KEY => true }.to_json])
  end

  def qualification_question_asked?
    @conversation.messages.where(sender: @assistant, private: false)
                 .exists?(['messages.additional_attributes @> ?', { Captain::Leads::QuestionBudget::ATTRIBUTE_KEY => true }.to_json])
  end

  def handed_off?
    return true unless @conversation.pending?

    Captain::Conversation::OwnershipService.new(conversation: @conversation, assistant: @assistant).waiting?
  end

  def recent_quiet_period_agent_messages
    last_incoming = public_messages.incoming.reorder(id: :desc).first
    scope = public_messages.outgoing.where(sender: @assistant)
    scope = scope.where('id > ?', last_incoming.id) if last_incoming.present?
    scope.reorder(id: :asc).to_a
  end

  def message_awaits_answer?(msg)
    intent = msg.additional_attributes.to_h[Captain::Reply::Attention::INTENT_KEY]
    return intent == 'awaiting_answer' if intent.present?
    return true if msg.additional_attributes.to_h[Captain::Leads::QuestionBudget::ATTRIBUTE_KEY].present?
    return true if Array(msg.additional_attributes.to_h[Captain::Reply::Plan::SEGMENT_KINDS_KEY]).include?('question')

    msg.content_type.in?([nil, 'text']) && Captain::Reply::Question.trailing?(msg.content)
  end
end
