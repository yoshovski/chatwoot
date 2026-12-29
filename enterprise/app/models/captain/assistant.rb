# == Schema Information
#
# Table name: captain_assistants
#
#  id                  :bigint           not null, primary key
#  config              :jsonb            not null
#  description         :text
#  guardrails          :jsonb
#  name                :string           not null
#  response_guidelines :jsonb
#  created_at          :datetime         not null
#  updated_at          :datetime         not null
#  account_id          :bigint           not null
#
# Indexes
#
#  index_captain_assistants_on_account_id  (account_id)
#
# rubocop:disable Metrics/ClassLength
class Captain::Assistant < ApplicationRecord
  include Captain::LeadSettings

  DESCRIPTION_LENGTH_LIMIT = 500
  OFF_LIMITS_MESSAGE_LENGTH_LIMIT = 500
  HANDOFF_MESSAGE_LENGTH_LIMIT = 500
  MAX_HANDOFF_RULES = 10
  HANDOFF_RULE_LENGTH_LIMIT = 300
  CITATION_SOURCES_STATE_KEY = :captain_v2_citation_sources
  CITATION_DETAILS_STATE_KEY = :captain_v2_citation_details
  PRODUCT_HANDLES_STATE_KEY = :captain_v2_product_handles
  PRODUCT_SEARCH_STATS_STATE_KEY = :captain_v2_product_search_stats
  ORDER_STATE_KEY = :captain_v2_order
  ORDER_CARD_FIELDS = %w[order_number created_at cancelled_at financial_status fulfillment_status status_page_url items fulfillments].freeze
  SHOPIFY_CATALOG_TOOL_IDS = %w[catalog_product_search browse_catalog].freeze
  AUTO_RESOLVE_MODES = %w[disabled legacy evaluated].freeze
  DEFAULT_INACTIVITY_THRESHOLD_MINUTES = 60
  MINIMUM_INACTIVITY_THRESHOLD_MINUTES = 5
  MAXIMUM_INACTIVITY_THRESHOLD_MINUTES = 1.day.in_minutes.to_i
  INACTIVITY_THRESHOLD_STEP_MINUTES = 5
  RESPONSE_WINDOWS = %w[always business_hours outside_business_hours].freeze
  DEFAULT_MAX_SUGGESTED_REPLIES = 3
  MINIMUM_MAX_SUGGESTED_REPLIES = 1
  MAXIMUM_MAX_SUGGESTED_REPLIES = 5
  TONE_INSTRUCTIONS = {
    'friendly' => 'Write in a warm, friendly tone.',
    'professional' => 'Write in a polite, professional tone.',
    'short' => 'Keep replies short and direct. Skip pleasantries.'
  }.freeze
  # Picks the business add-on of the reply prompt; detected while writing the business profile, changeable in settings.
  BUSINESS_TYPES = %w[commerce software subscription services general].freeze
  # Customers of these businesses mostly ask how to do something, which reads best as short numbered steps.
  # Shops answer in one or two sentences and show details on product cards; everyone else gets steps, lists and links.
  COMPACT_BUSINESS_TYPES = %w[commerce].freeze
  # How much a reply may say; balanced when unset. Custom uses the user's own answer_length_prompt.
  ANSWER_LENGTHS = %w[short balanced detailed custom].freeze
  HELPFUL_LINKS_MODES = %w[automatic on_request].freeze
  DEFAULT_HELPFUL_LINKS_MODE = 'automatic'.freeze
  # The length rule of the reply prompt, per answer format. Shown in settings so users can start a custom one from it.
  ANSWER_LENGTH_INSTRUCTIONS = {
    'guide' => {
      'short' => 'Open with the answer in one or two sentences and keep replies under about 80 words; ' \
                 'add detail only when it changes what the customer does.',
      'balanced' => 'Open with a one-sentence answer. Simple facts stay one or two sentences. For how-to, setup and overview ' \
                    'questions, give a short intro, then the steps or options with their links, then one closing line for ' \
                    'what to do next if the sources say it. Keep replies under about 250 words.',
      'detailed' => 'Open with a one-sentence answer. Simple facts stay one or two sentences. For how-to, setup and overview ' \
                    'questions, give everything the sources say the customer needs: prerequisites, each step, the options ' \
                    'and their limits. Keep replies under about 400 words.'
    },
    'compact' => {
      'short' => 'Keep replies to one short sentence (about 25 words) unless the customer asks for details or steps. ' \
                 'Product details belong in product cards, not in the text.',
      'balanced' => 'Keep replies to one or two short sentences (about 40 words) unless the customer asks for details or steps. ' \
                    'Product details belong in product cards, not in the text.',
      'detailed' => 'Keep replies to two to four short sentences (about 80 words) unless the customer asks for more. ' \
                    'Product details belong in product cards, not in the text.'
    }
  }.freeze
  CUSTOM_PROMPT_LENGTH_LIMIT = 1000
  # "Can't do X → offer Y": what the agent says it can't do, and the next step it offers instead.
  LIMIT_OFFERS = %w[handoff email_followup link text].freeze
  MAX_LIMITS = 15
  LIMIT_CANNOT_LENGTH_LIMIT = 200
  LIMIT_VALUE_LENGTH_LIMIT = 300
  # A guideline or scenario step that asks for this gets the separate_parts field in the reply schema.
  SEPARATE_MESSAGE_PATTERN = /\b(?:separate|own|new|second|another) (?:message|bubble)\b/i

  include Avatarable
  include Concerns::CaptainToolsHelpers
  include Concerns::Agentable

  self.table_name = 'captain_assistants'

  belongs_to :account
  has_many :documents, class_name: 'Captain::Document', dependent: :destroy_async
  has_many :website_sources, class_name: 'Captain::WebsiteSource', dependent: :destroy_async
  has_one :knowledge_brief, class_name: 'Captain::KnowledgeBrief', dependent: :destroy
  has_many :knowledge_analysis_runs, class_name: 'Captain::KnowledgeAnalysisRun', dependent: :destroy_async
  has_many :document_analyses, class_name: 'Captain::DocumentAnalysis', dependent: :destroy_async
  has_many :responses, class_name: 'Captain::AssistantResponse', dependent: :destroy_async
  has_many :faq_suggestions, class_name: 'Captain::FaqSuggestion', dependent: :destroy_async
  has_many :knowledge_gaps, class_name: 'Captain::KnowledgeGap', dependent: :destroy_async
  has_many :captain_inboxes,
           class_name: 'CaptainInbox',
           foreign_key: :captain_assistant_id,
           dependent: :destroy_async
  has_many :inboxes,
           through: :captain_inboxes
  has_many :messages, as: :sender, dependent: :nullify
  has_many :copilot_threads, dependent: :destroy_async
  has_many :scenarios, class_name: 'Captain::Scenario', dependent: :destroy_async
  has_many :agent_sessions, class_name: 'Captain::AgentSession', dependent: :destroy_async
  has_many :conversation_outcomes, dependent: :destroy_async
  has_many :assigned_conversations, as: :ai_assignee, class_name: '::Conversation', foreign_key: :assignee_agent_bot_id,
                                    dependent: :nullify, inverse_of: :ai_assignee

  PRODUCT_CACHE_STATE_KEY = :captain_v2_product_cache

  store_accessor :config, :temperature, :feature_faq, :feature_memory, :feature_contact_attributes, :product_name,
                 :auto_resolve_mode, :auto_resolve_after, :send_inactivity_resolution_message, :response_window,
                 :continue_while_waiting, :suggested_replies, :max_suggested_replies, :product_cards,
                 :link_allowlist, :image_allowlist, :handoff_safety_net, :handoff_safety_net_keywords,
                 :reply_labels, :reply_label_keywords, :outcome_labels,
                 :handoff_fallback_agent_id, :handoff_fallback_team_id, :tone, :off_limits_message, :business_type,
                 :handoff_when_online, :handoff_when_offline, :offline_handoff_message, :no_handoff_message, :handoff_rules,
                 :answer_length, :tone_prompt, :answer_length_prompt, :follow_up_questions, :helpful_links_mode,
                 :handoff_form_message, :handoff_collect_name, :handoff_collect_phone, :limits

  BOOLEAN_CONFIG_KEYS = %w[
    feature_faq
    feature_memory
    feature_citation
    feature_contact_attributes
    continue_while_waiting
    send_inactivity_resolution_message
    suggested_replies
    product_cards
    handoff_safety_net
    reply_labels
    outcome_labels
    follow_up_questions
    handoff_collect_name
    handoff_collect_phone
    summary_private_note
    lead_private_note
    action_private_note
  ].freeze

  before_validation :set_default_auto_resolve_mode, on: :create
  before_validation :set_knowledge_processing_version, on: :create
  before_validation :normalize_auto_resolve_after
  before_validation :normalize_boolean_config_attributes
  before_validation :normalize_max_suggested_replies
  before_validation :normalize_allowlists
  before_validation :normalize_keywords
  before_validation :normalize_fallback_assignments

  validates :name, presence: true
  validates :description, presence: true, length: { maximum: DESCRIPTION_LENGTH_LIMIT }
  validates :account_id, presence: true
  validates_with Captain::AudienceValidator
  validate :validate_response_window
  validate :validate_handoff_fallback_assignments
  validates :auto_resolve_mode, inclusion: { in: AUTO_RESOLVE_MODES }
  validates :send_inactivity_resolution_message, inclusion: { in: [true, false] }
  validates :auto_resolve_after,
            numericality: {
              only_integer: true,
              greater_than_or_equal_to: MINIMUM_INACTIVITY_THRESHOLD_MINUTES,
              less_than_or_equal_to: MAXIMUM_INACTIVITY_THRESHOLD_MINUTES
            },
            allow_nil: true
  validates :tone, inclusion: { in: [*TONE_INSTRUCTIONS.keys, 'custom'] }, allow_blank: true
  validates :tone_prompt, presence: true, if: -> { tone == 'custom' }
  validates :answer_length_prompt, presence: true, if: -> { answer_length == 'custom' }
  validates :tone_prompt, :answer_length_prompt, length: { maximum: CUSTOM_PROMPT_LENGTH_LIMIT }
  validates :business_type, inclusion: { in: BUSINESS_TYPES }, allow_blank: true
  validates :answer_length, inclusion: { in: ANSWER_LENGTHS }, allow_blank: true
  validates :helpful_links_mode, inclusion: { in: HELPFUL_LINKS_MODES }, allow_nil: true
  validates :off_limits_message, length: { maximum: OFF_LIMITS_MESSAGE_LENGTH_LIMIT }
  validates :handoff_when_online, :handoff_when_offline, inclusion: { in: Captain::Conversation::HandoffPolicy::ACTIONS }, allow_blank: true
  validates :offline_handoff_message, :no_handoff_message, :handoff_form_message, length: { maximum: HANDOFF_MESSAGE_LENGTH_LIMIT }
  validate :validate_reply_locales
  validate :validate_localized_messages
  after_save_commit :schedule_message_translations, if: :saved_change_to_config?
  validate :validate_handoff_rules
  validate :validate_limits
  validate :validate_reply_policy
  validate :validate_email_templates
  validates :max_suggested_replies,
            numericality: {
              only_integer: true,
              greater_than_or_equal_to: MINIMUM_MAX_SUGGESTED_REPLIES,
              less_than_or_equal_to: MAXIMUM_MAX_SUGGESTED_REPLIES
            },
            allow_nil: true

  scope :ordered, -> { order(created_at: :desc) }

  scope :for_account, ->(account_id) { where(account_id: account_id) }

  def available_name
    name
  end

  def engages?(contact, conversation)
    responds_to_audience?(contact, conversation) && available_now?(conversation)
  end

  def responds_to_audience?(contact, conversation)
    return true if config['audience'].blank?

    Captain::AudienceMatcher.new(config['audience']).matches?(contact, conversation)
  end

  def available_now?(conversation)
    response_window = config['response_window']
    return true if response_window.blank? || response_window == 'always'

    inbox = conversation.inbox
    return true unless inbox.working_hours_enabled?

    response_window == 'business_hours' ? !inbox.out_of_office? : inbox.out_of_office?
  end

  def auto_resolve_mode
    config.fetch('auto_resolve_mode') { account&.captain_auto_resolve_mode || 'evaluated' }
  end

  def limits = config.fetch('limits', [])

  def separate_parts_requested?
    (Array(response_guidelines) + scenarios.enabled.pluck(:instruction)).any? { |text| text.to_s.match?(SEPARATE_MESSAGE_PATTERN) }
  end

  def inactive_conversation_resolution_disabled?
    auto_resolve_mode == 'disabled'
  end

  def evaluate_inactive_conversations_before_resolving?
    auto_resolve_mode == 'evaluated'
  end

  def inactivity_threshold_minutes
    return DEFAULT_INACTIVITY_THRESHOLD_MINUTES unless account.feature_enabled?('captain_integration_v2')

    (config['auto_resolve_after'] || DEFAULT_INACTIVITY_THRESHOLD_MINUTES).to_i
  end

  def send_inactivity_resolution_message
    return true unless account.feature_enabled?('captain_integration_v2')

    val = config.fetch('send_inactivity_resolution_message', true)
    return true if val.nil?

    ActiveModel::Type::Boolean.new.cast(val)
  end

  def send_inactivity_resolution_message?
    send_inactivity_resolution_message
  end

  # Order tracking only needs a connected store and its tool key. The catalog tools also need the catalog sync on.
  def shopify_order_tracking_available? = shopify_tools_hook.present?

  def shopify_catalog_tools_available?
    shopify_tools_hook&.shopify_catalog_client_status == 'on'
  end

  def commerce_enabled? = shopify_catalog_tools_available? || shopify_order_tracking_available?

  def available_agent_tools
    tools = self.class.built_in_agent_tools.dup
    tools.reject! { |tool| SHOPIFY_CATALOG_TOOL_IDS.include?(tool[:id]) } unless shopify_catalog_tools_available?
    tools.reject! { |tool| tool[:id] == 'track_order' } unless shopify_order_tracking_available?

    custom_tools = account.captain_custom_tools.enabled.map(&:to_tool_metadata)
    tools.concat(custom_tools)
    # MCP tools are for scenarios only: the instruction names when the AI agent may call them.
    tools.concat(account.captain_mcp_servers.flat_map(&:tool_metadata))

    tools
  end

  def available_tool_ids = available_agent_tools.pluck(:id)

  def known_tool_ids
    self.class.built_in_tool_ids + account.captain_custom_tools.pluck(:slug) +
      account.captain_mcp_servers.flat_map { |server| server.tools.pluck('id') }
  end

  def agent_name
    name.parameterize(separator: '_')
  end

  def handoff_fallback_agent
    return if handoff_fallback_agent_id.blank?

    account&.users&.find_by(id: handoff_fallback_agent_id)
  end

  def handoff_fallback_team
    return if handoff_fallback_team_id.blank?

    account&.teams&.find_by(id: handoff_fallback_team_id)
  end

  # Scenarios start from these tools too, so they can search knowledge and products mid-flow.
  def agent_tools
    tool_ids = %w[faq_lookup handoff]
    tool_ids += %w[save_lead_details request_lead_followup] if leads_enabled?
    tool_ids += SHOPIFY_CATALOG_TOOL_IDS if shopify_catalog_tools_available?
    tool_ids << 'track_order' if shopify_order_tracking_available?

    tools = tool_ids.map { |tool_id| self.class.resolve_tool_class(tool_id).new(self) }
    tools.concat(account.captain_custom_tools.enabled.map { |custom_tool| custom_tool.tool(self) })
  end

  def push_event_data
    assistant_event_data
  end

  def webhook_data
    assistant_event_data
  end

  def customer_visible_citation_urls(citation_sources, details: {}, allowed_product_handles: nil)
    Captain::Knowledge::CitationSources.new(self).urls(
      citation_sources,
      details: details,
      allowed_product_handles: allowed_product_handles
    )
  end

  # Reference visibility controls the source card/footer, independently of helpful links in the answer.
  # Citations are kept either way.
  def citations_enabled?
    ActiveModel::Type::Boolean.new.cast(config['feature_citation']) == true
  end

  def handoff_safety_net?
    ActiveModel::Type::Boolean.new.cast(config['handoff_safety_net']) == true
  end

  def reply_labels?
    ActiveModel::Type::Boolean.new.cast(config['reply_labels']) == true
  end

  def outcome_labels?
    ActiveModel::Type::Boolean.new.cast(config['outcome_labels']) == true
  end

  def trusted_citation_urls(run_result)
    citation_document_ids = run_result&.context&.dig(:state, CITATION_SOURCES_STATE_KEY) || {}
    details = run_result&.context&.dig(:state, CITATION_DETAILS_STATE_KEY) || {}
    product_handles = run_result_product_handles(run_result)
    customer_visible_citation_urls(citation_document_ids, details: details, allowed_product_handles: product_handles)
  end

  # Index => page or document title, for the source links under a reply.
  def citation_titles(run_result)
    state = run_result&.context&.dig(:state) || {}
    details = state.fetch(CITATION_DETAILS_STATE_KEY, {})
    state.fetch(CITATION_SOURCES_STATE_KEY, {}).to_h { |index, reference| [index.to_i, details.dig(reference, :title)] }.compact
  end

  def run_result_product_handles(run_result)
    state = run_result&.context&.dig(:state)
    state&.dig(PRODUCT_HANDLES_STATE_KEY) || state&.dig(:product_handles)
  end

  def run_result_order(run_result)
    run_result&.context&.dig(:state, ORDER_STATE_KEY)
  end

  def run_result_product_search_stats(run_result)
    state = run_result&.context&.dig(:state)
    return unless state

    raw_stats = state[PRODUCT_SEARCH_STATS_STATE_KEY] || state[:product_search_stats] || state['product_search_stats']
    return if raw_stats.blank?

    stats = raw_stats.with_indifferent_access
    { searches: stats[:searches].to_i, results: stats[:results].to_i }
  end

  def prompt_context
    context = {
      name: name,
      description: description,
      product_name: config['product_name'] || 'this product',
      commerce_enabled: commerce_enabled?,
      feature_citation: citations_enabled?,
      scenarios: scenarios.enabled.map do |scenario|
        {
          title: scenario.title,
          key: Agents::Helpers::NameNormalizer.to_tool_name(scenario.handoff_key),
          description: scenario.description
        }
      end,
      tone_instruction: tone_instruction,
      off_limits_message: off_limits_message.presence,
      response_guidelines: response_guidelines || [],
      guardrails: guardrails || [], handoff_rules: handoff_rules || []
    }
    context.merge(Captain::Behaviour.for(self).prompt_context, Captain::Knowledge::BriefPrompt.new(self).context)
  end

  def tone_instruction
    tone == 'custom' ? tone_prompt : TONE_INSTRUCTIONS[tone]
  end

  # The business add-on and answer shape of the reply prompt.
  def business_prompt_context
    type = effective_business_type
    format = answer_format
    length = answer_length.presence || 'balanced'
    { business_type: type, answer_format: format, answer_length: length,
      answer_length_instruction: length == 'custom' ? answer_length_prompt : ANSWER_LENGTH_INSTRUCTIONS[format][length],
      follow_up_questions: follow_up_questions?, helpful_links_mode: helpful_links_mode || DEFAULT_HELPFUL_LINKS_MODE,
      published_pricing_enabled: config['published_pricing_enabled'] == true }
  end

  def answer_format
    COMPACT_BUSINESS_TYPES.include?(effective_business_type) ? 'compact' : 'guide'
  end

  # The type the user chose, else the one detected from their knowledge, else a connected store makes it commerce.
  def effective_business_type
    business_type.presence || detected_business_type || (commerce_enabled? ? 'commerce' : 'general')
  end

  def detected_business_type
    knowledge_brief&.published&.dig('business_type') || knowledge_brief&.draft&.dig('business_type')
  end

  def published_knowledge_context
    return {} unless config['knowledge_brief_enabled'] == true

    knowledge_brief&.prompt_context || {}
  end

  def default_avatar_url
    "#{ENV.fetch('FRONTEND_URL', nil)}/assets/images/dashboard/captain/ai-agent-avatar.svg"
  end

  # The handoff summary is also posted as a private note until the mobile app shows the summary card.
  def summary_private_note?
    config['summary_private_note'] != false
  end

  # Lead and action notes are off unless turned on; agents created before the AI summary keep them on (migration).
  def lead_private_note?
    config['lead_private_note'] == true
  end

  def action_private_note?
    config['action_private_note'] == true
  end

  def continue_while_waiting?
    return false if config.blank?

    ActiveModel::Type::Boolean.new.cast(config['continue_while_waiting']) == true
  end

  # On unless turned off: a targeted question about the customer's setup or next step.
  def follow_up_questions?
    config['follow_up_questions'] != false
  end

  def suggested_replies?
    return false if config.blank?

    ActiveModel::Type::Boolean.new.cast(config['suggested_replies']) == true
  end

  def max_suggested_replies
    val = config&.dig('max_suggested_replies')
    return DEFAULT_MAX_SUGGESTED_REPLIES if val.blank?

    val.to_i.clamp(MINIMUM_MAX_SUGGESTED_REPLIES, MAXIMUM_MAX_SUGGESTED_REPLIES)
  end

  def product_cards?
    return false if config.blank?

    ActiveModel::Type::Boolean.new.cast(config['product_cards']) == true
  end

  def link_allowlist
    configured = Array(config&.dig('link_allowlist')).map(&:to_s).map(&:strip).reject(&:blank?)
    return configured if configured.present?

    default_link_allowlist
  end

  def image_allowlist
    configured = Array(config&.dig('image_allowlist')).map(&:to_s).map(&:strip).reject(&:blank?)
    return configured if configured.present?

    default_image_allowlist
  end

  def default_link_allowlist
    ['*']
  end

  def default_image_allowlist
    ['https://cdn.shopify.com/', *shopify_store_base_urls.map { |base_url| "#{base_url}cdn/" }]
  end

  # The connected store's myshopify domain (with and without www) and its public storefront.
  def shopify_store_base_urls
    hook = account.hooks.find_by(app_id: 'shopify')
    return [] unless hook&.shopify_connected? && hook.reference_id.present?

    domain = hook.reference_id.downcase.strip
    base_urls = ["https://#{domain}/"]
    base_urls << "https://www.#{domain}/" unless domain.start_with?('www.')
    if hook.shopify_storefront_url.present?
      storefront_url = hook.shopify_storefront_url.strip
      storefront_url = "https://#{storefront_url}" unless storefront_url.start_with?('http://', 'https://')
      base_urls << "#{storefront_url.chomp('/')}/"
    end
    base_urls.uniq
  end

  # 1: original extraction and chunks; 2: cleaned and curated website text; 3: site-independent cleaning
  # and packed parent-child chunks. Existing agents keep their version until an operator opts them in.
  def knowledge_processing_version = config['knowledge_processing_version'].to_i

  private

  def set_knowledge_processing_version
    self.config = { 'knowledge_processing_version' => 3 }.merge(config)
  end

  def validate_reply_locales
    available = I18n.available_locales.map(&:to_s)
    default = config['default_reply_locale']
    allowed = config.fetch('allowed_reply_locales', [])
    return if [nil, *available].include?(default) && allowed.is_a?(Array) && allowed.intersection(available) == allowed &&
              (allowed.empty? || allowed.include?(default))

    errors.add(:config, I18n.t('captain.reply_languages.invalid_settings'))
  end

  def validate_localized_messages
    return if Captain::LocalizedMessages.new(config).valid_settings?

    errors.add(:config, I18n.t('captain.reply_languages.invalid_translations'))
  end

  def schedule_message_translations
    before, after = saved_change_to_config
    inputs = Captain::LocalizedMessages.new(after).generation_inputs
    return if (inputs - Captain::LocalizedMessages.new(before || {}).generation_inputs).empty?

    Captain::TranslateAssistantMessagesJob.perform_later(id)
  end

  def validate_email_templates
    Captain::EmailTemplates.errors(config['email_templates']).each { |message| errors.add(:email_templates, message) }
  end

  def validate_reply_policy
    errors.add(:config, :invalid) if config.key?('reply_policy') && !Captain::ReplyPolicy.valid?(config['reply_policy'])
  end

  def validate_limits
    valid = limits.is_a?(Array) && limits.size <= MAX_LIMITS && limits.all? { |limit| valid_limit?(limit) }
    errors.add(:limits, :invalid) unless valid
  end

  def valid_limit?(limit)
    return false unless limit.is_a?(Hash) && (limit.keys.map(&:to_s) - %w[cannot offer value]).empty?

    limit = limit.with_indifferent_access
    valid_limit_text?(limit[:cannot]) && LIMIT_OFFERS.include?(limit[:offer]) && valid_limit_value?(limit[:offer], limit[:value])
  end

  def valid_limit_text?(text) = text.is_a?(String) && text.strip.present? && text.length <= LIMIT_CANNOT_LENGTH_LIMIT

  def valid_limit_value?(offer, value)
    return false unless value.nil? || (value.is_a?(String) && value.length <= LIMIT_VALUE_LENGTH_LIMIT)
    return http_url?(value) if offer == 'link'

    offer != 'text' || value.to_s.strip.present?
  end

  def http_url?(value)
    uri = URI.parse(value.to_s.strip)
    uri.is_a?(URI::HTTP) && uri.host.present?
  rescue URI::InvalidURIError
    false
  end

  def shopify_tools_hook
    return unless Shopify::FeatureGate.workspace_enabled?(account)

    hook = account.hooks.find_by(app_id: 'shopify')
    hook if hook&.shopify_connected? && hook.shopify_tool_key.present?
  end

  def assistant_event_data
    {
      id: id,
      name: name,
      available_name: name,
      avatar_url: avatar_url.presence || default_avatar_url,
      description: description,
      created_at: created_at,
      type: 'captain_assistant'
    }
  end

  def normalize_auto_resolve_after
    threshold = Integer(auto_resolve_after.to_s, exception: false)
    return unless threshold&.between?(MINIMUM_INACTIVITY_THRESHOLD_MINUTES, MAXIMUM_INACTIVITY_THRESHOLD_MINUTES)

    # Keep API values aligned with the five minute options available in the settings UI.
    self.auto_resolve_after = (threshold.fdiv(INACTIVITY_THRESHOLD_STEP_MINUTES).round * INACTIVITY_THRESHOLD_STEP_MINUTES)
  end

  def normalize_boolean_config_attributes
    return unless config.is_a?(Hash)

    BOOLEAN_CONFIG_KEYS.each do |key|
      next unless config.key?(key)

      config[key] = ActiveModel::Type::Boolean.new.cast(config[key])
    end
  end

  def normalize_max_suggested_replies
    return if config.blank? || config['max_suggested_replies'].blank?

    count = Integer(config['max_suggested_replies'].to_s, exception: false)
    self.max_suggested_replies = count.clamp(MINIMUM_MAX_SUGGESTED_REPLIES, MAXIMUM_MAX_SUGGESTED_REPLIES) if count
  end

  def normalize_allowlists
    return unless config.is_a?(Hash)

    normalize_allowlist_key('link_allowlist')
    normalize_allowlist_key('image_allowlist')
  end

  def normalize_allowlist_key(key)
    return unless config.key?(key)

    config[key] = Array(config[key]).map(&:to_s).map(&:strip).reject(&:blank?).uniq
  end

  def normalize_keywords
    return unless config.is_a?(Hash)

    normalize_safety_net_keywords
    normalize_reply_label_keywords
  end

  def normalize_safety_net_keywords
    return unless config.key?('handoff_safety_net_keywords')

    config['handoff_safety_net_keywords'] = Array(config['handoff_safety_net_keywords']).map(&:to_s).map(&:strip).reject(&:blank?)
  end

  def normalize_reply_label_keywords
    return unless config.key?('reply_label_keywords')

    raw = config['reply_label_keywords']
    config['reply_label_keywords'] = if raw.is_a?(Hash)
                                       raw.transform_values { |v| Array(v).map(&:to_s).map(&:strip).reject(&:blank?) }
                                     else
                                       {}
                                     end
  end

  def validate_response_window
    response_window = config['response_window']
    return if response_window.blank?

    errors.add(:config, 'invalid response_window') unless RESPONSE_WINDOWS.include?(response_window)
  end

  def set_default_auto_resolve_mode
    return if config.key?('auto_resolve_mode')

    self.auto_resolve_mode = account&.captain_auto_resolve_mode || 'evaluated'
  end

  def normalize_fallback_assignments
    return unless config.is_a?(Hash)

    %w[handoff_fallback_agent_id handoff_fallback_team_id].each do |key|
      if config.key?(key)
        val = config[key]
        config[key] = val.present? ? Integer(val.to_s, exception: false) : nil
      elsif config.key?(key.to_sym)
        val = config.delete(key.to_sym)
        config[key] = val.present? ? Integer(val.to_s, exception: false) : nil
      end
    end
  end

  def validate_handoff_rules
    return if handoff_rules.nil?
    return if handoff_rules.is_a?(Array) && handoff_rules.size <= MAX_HANDOFF_RULES && handoff_rules.all? { |rule| valid_handoff_rule?(rule) }

    errors.add(:handoff_rules, "must be at most #{MAX_HANDOFF_RULES} rules of up to #{HANDOFF_RULE_LENGTH_LIMIT} characters")
  end

  def valid_handoff_rule?(rule) = rule.is_a?(String) && rule.strip.present? && rule.length <= HANDOFF_RULE_LENGTH_LIMIT

  def validate_handoff_fallback_assignments
    validate_handoff_fallback_agent
    validate_handoff_fallback_team
  end

  def validate_handoff_fallback_agent
    return if handoff_fallback_agent_id.blank?
    return unless account

    agent = account.users.find_by(id: handoff_fallback_agent_id)
    unless agent
      errors.add(:handoff_fallback_agent_id, 'must belong to the account')
      return
    end

    return if inboxes.empty?
    return if inboxes.all? { |inbox| inbox.inbox_members.exists?(user_id: agent.id) }

    errors.add(:handoff_fallback_agent_id, 'must be a member of the inbox')
  end

  def validate_handoff_fallback_team
    return if handoff_fallback_team_id.blank?
    return unless account

    return if account.teams.exists?(id: handoff_fallback_team_id)

    errors.add(:handoff_fallback_team_id, 'must belong to the account')
  end
end
# rubocop:enable Metrics/ClassLength
