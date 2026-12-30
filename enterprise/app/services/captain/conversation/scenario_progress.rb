# The delivered assistant message owns the workflow. Only server-side contact fields
# can advance configured checkpoints. No history text or model output counts as a receipt.
class Captain::Conversation::ScenarioProgress
  FIELDS = %w[name email phone_number].freeze
  KEY = 'captain_scenario'.freeze
  EXIT = /\A(?:stop|cancel|start over|never mind|cancelar|empezar de nuevo|abbrechen|neu anfangen|annulla|ricomincia)[.!]?\z/i
  PAUSE = /\A(?:new topic|change topic|otro tema|cambiar de tema|anderes thema|thema wechseln|cambia argomento|altro argomento)[.!]?\z/i
  RESUME = /\A(?:resume|continue where we left off|retomar|continuar|fortsetzen|weitermachen|riprendi|continua)[.!]?\z/i

  def self.valid?(steps)
    return false unless steps.is_a?(Array) && steps.length <= 30

    steps.all? { |step| valid_step?(step) }
  end

  def self.valid_step?(step)
    return false unless step.is_a?(Hash) && step.keys.sort == %w[field locale question scenario_id]
    return false unless step['scenario_id'].is_a?(Integer) && step['scenario_id'].positive?

    FIELDS.include?(step['field']) && valid_copy?(step['locale'], step['question'])
  end

  def self.valid_copy?(locale, question)
    locale.is_a?(String) && I18n.locale_available?(locale) && question.is_a?(String) && question.strip.length.between?(3, 240)
  end

  def initialize(assistant, conversation)
    @assistant = assistant
    @conversation = conversation
    @steps = Array(assistant.config.dig('reply_policy', 'scenario_steps'))
  end

  def configured? = @conversation.present? && @steps.any?

  def pending?(scenario)
    configured? && steps_for(scenario).any? { |step| missing?(step['field']) }
  end

  def restore!(history, text)
    @paused = nil
    last = history.reverse_each.find { |item| item[:role] == :assistant }
    return unless @conversation && last
    return reset(history) if last[:agent_name].blank? && history.any? { |entry| entry[:scenario_progress] }

    restore_checkpoint(history, last, text)
  end

  def apply!(response, run_context)
    response.delete(KEY)
    return unless configured? && run_context
    return if response['handoff_requested'] || run_context[:captain_v2_handoff_tool_called]

    scenario = find_scenario(run_context[:current_agent])
    return carry_pause(response, run_context) unless scenario

    return if steps_for(scenario).empty?

    response[KEY] = snapshot(scenario)
    add_required_question(response, scenario, run_context)
  end

  private

  def restore_checkpoint(history, last, text)
    return if last[:agent_name].blank?

    saved = last[:scenario_progress]
    return restore_pause(history, last, saved, text) if saved.is_a?(Hash) && saved['paused'] == true
    return unless last[:agent_name].start_with?('scenario_') && (configured? || saved)

    restore_active(history, last, saved, text)
  end

  def carry_pause(response, run_context)
    response[KEY] = @paused if @paused && run_context[:current_agent] == @assistant.agent_name
  end

  def restore_active(history, last, saved, text)
    scenario = find_scenario(last[:agent_name])
    return reset(history) unless scenario && current_version?(scenario, saved)
    return reset(history) if exit?(text)
    return unless text.to_s.squish.match?(PAUSE)

    @paused = snapshot(scenario).merge('paused' => true) if steps_for(scenario).any?
    reset(history)
  end

  # Only an explicit return can select a paused scenario. Carry one checkpoint
  # across normal answers, never across a human turn or resolution boundary.
  def restore_pause(history, last, saved, text)
    scenario = @assistant.scenarios.enabled.find_by(id: saved['id'], account_id: @conversation.account_id)
    return reset(history) unless last[:agent_name] == @assistant.agent_name && scenario && current_version?(scenario, saved)
    return reset(history) if exit?(text)

    if text.to_s.squish.match?(RESUME)
      reset(history)
      last[:agent_name] = scenario.handoff_key
      return :resumed
    end

    @paused = snapshot(scenario).merge('paused' => true)
    reset(history)
  end

  def reset(history)
    history.each { |item| item[:agent_name] = nil }
    :reset
  end

  def add_required_question(response, scenario, run_context)
    field = response[KEY]['remaining'].first
    return if field.blank? || Captain::Leads::ContactPermission.new(@conversation).declined?

    clarify(response, scenario, field, run_context)
  end

  def current_version?(scenario, saved)
    return saved.nil? if steps_for(scenario).empty?

    saved.is_a?(Hash) && saved['id'] == scenario.id && saved['version'] == version(scenario)
  end

  def snapshot(scenario)
    fields = steps_for(scenario).pluck('field').uniq
    remaining = fields.select { |field| missing?(field) }
    { 'id' => scenario.id, 'version' => version(scenario), 'validated' => fields - remaining, 'remaining' => remaining }
  end

  def clarify(response, scenario, field, run_context)
    locale = run_context.dig(:state, Captain::Conversation::CustomerLocale::STATE_KEY).presence || @assistant.account.locale
    step = steps_for(scenario).find { |item| item['locale'] == locale.to_s && item['field'] == field }
    return unless step

    response['follow_up'] = { 'kind' => 'clarification', 'text' => step['question'] }
    response['suggested_replies'] = []
    response.delete('if_quiet')
  end

  def exit?(text)
    text.to_s.squish.match?(EXIT) || Captain::Leads::ContactPermission.new(@conversation).declined?
  end

  def find_scenario(name)
    return unless name.to_s.start_with?('scenario_')

    @assistant.scenarios.enabled.where(account_id: @conversation.account_id).detect { |scenario| scenario.handoff_key == name }
  end

  def steps_for(scenario) = @steps.select { |step| step['scenario_id'] == scenario.id }

  def version(scenario)
    Digest::SHA256.hexdigest([scenario.updated_at.utc.iso8601(6), steps_for(scenario)].to_json)
  end

  def missing?(field)
    contact = @conversation.contact
    case field
    when 'name' then Captain::Conversation::ContactCaptureService.missing_name?(contact)
    when 'email' then !contact.email.to_s.match?(URI::MailTo::EMAIL_REGEXP)
    when 'phone_number' then !contact.phone_number.to_s.match?(/\A\+[1-9]\d{6,14}\z/)
    end
  end
end
