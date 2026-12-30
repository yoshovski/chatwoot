# What every reply prompt knows about this conversation. The direct answer, the main agent and the scenarios all read it
# from here, so the agent does not forget the visitor when another part of it answers.
module Captain::Assistant::PromptContext
  KEYS = %i[message_length_limit ownership_instruction lead_questions_remaining lead_intake first_ai_reply conversation_memory
            suggested_replies_enabled max_suggested_replies product_cards_enabled].freeze
  # Left out when unknown, so a template can tell "no" from "not set".
  OPTIONAL_KEYS = %i[welcomed_early turn handoff_tool_disabled prefetched_evidence customer_language].freeze

  def self.from_state(state)
    config = state[:assistant_config] || {}
    context = KEYS.index_with { |key| state[key] }.merge(
      current_time: current_time(state[:timezone]),
      conversation: state[:conversation] || {},
      visitor_context: Captain::Assistant::VisitorContext.from_state(state),
      contact: config['feature_contact_attributes'].present? ? state[:contact] : nil,
      campaign: state[:campaign] || {},
      reply_locale: state[Captain::Conversation::CustomerLocale::STATE_KEY],
      feature_citation: ActiveModel::Type::Boolean.new.cast(config['feature_citation']) == true
    )
    context[:commerce_enabled] = state[:commerce_enabled] if state.key?(:commerce_enabled)
    context.merge(state.slice(*OPTIONAL_KEYS).compact_blank)
  end

  def self.current_time(timezone)
    zone = ActiveSupport::TimeZone[timezone] if timezone.present?
    (zone ? Time.current.in_time_zone(zone) : Time.current).strftime('%A, %B %d, %Y %I:%M %p %Z')
  end
  private_class_method :current_time
end
