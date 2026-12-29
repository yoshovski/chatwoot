class Captain::Llm::ConversationFaqService < Llm::BaseAiService
  include Integrations::LlmInstrumentation

  class SuggestionChangedError < StandardError; end

  DISTANCE_THRESHOLD = 0.3
  MATCH_LIMIT = 5
  LLM_FEATURE = 'conversation_faq_generation'.freeze

  def self.language_for(conversation)
    language = conversation.account.locale.presence || I18n.default_locale.to_s
    language.to_s.tr('-', '_').split('_').first.downcase
  end

  def initialize(assistant, conversation)
    super(feature: LLM_FEATURE, account: conversation.account, fallback_model: Llm::Models.default_model_for(LLM_FEATURE))
    @assistant = assistant
    @conversation = conversation
    @embedding_service = Captain::Llm::EmbeddingService.new(account_id: conversation.account_id) unless conversation.account.dify_knowledge_enabled?
  end

  def generate_suggestions
    return [] unless conversation.first_reply_created_at

    @content = Captain::Llm::ConversationFaqContentService.new(assistant, conversation).generate
    return [] if content.blank?

    candidates = generate
    return [] unless content == Captain::Llm::ConversationFaqContentService.new(assistant, conversation.reload).generate

    candidates.map { |faq| route_candidate(faq) }
  end

  private

  attr_reader :content, :conversation, :assistant, :embedding_service

  def route_candidate(faq)
    embedding = embedding_service&.get_embedding(candidate_text(faq))

    return discard_observation(faq) if matching_record(approved_faqs, faq, embedding)
    return discard_observation(faq) if matching_record(dismissed_suggestions_for_language, faq, embedding)

    suggestion = matching_record(open_suggestions_for_language, faq, embedding)
    matched_content = suggestion&.slice('question', 'answer')
    suggestion ||= assistant.faq_suggestions.create!(
      question: faq.fetch('question'),
      answer: faq.fetch('answer'),
      embedding: embedding,
      language: faq_language
    )

    attach_observation(suggestion, faq, matched_content)
  end

  def matching_record(relation, faq, embedding)
    candidates = likely_matches(relation, embedding, faq)
    exact = candidates.find { |record| record.question == faq['question'] && record.answer == faq['answer'] }
    exact || candidates.find { |record| same_faq?(faq, record) }
  end

  def likely_matches(relation, embedding, faq)
    return [] unless relation.exists?

    return Captain::Knowledge::FaqMatches.new(assistant).candidates(relation, candidate_text(faq)) if conversation.account.dify_knowledge_enabled?

    ApplicationRecord.transaction do
      # Force an exact search because IVFFlat can miss matches after relation filters.
      # SET LOCAL keeps the planner change scoped to this transaction.
      ApplicationRecord.connection.execute('SET LOCAL enable_indexscan = off')
      relation
        .nearest_neighbors(:embedding, embedding, distance: 'cosine')
        .limit(MATCH_LIMIT)
        .select { |record| record.neighbor_distance < DISTANCE_THRESHOLD }
    end
  end

  def numeric_conditions(question, answer)
    [question, answer].map do |text|
      text.to_s.downcase.scan(/(?:[<>]=?|at least|at most|over|under|more than|less than|up to)?\s*\p{Sc}?\d+(?:[.,]\d+)*%?/).map(&:strip)
    end
  end

  def same_numeric_conditions?(candidate, existing_record)
    numeric_conditions(candidate['question'], candidate['answer']) == numeric_conditions(existing_record.question, existing_record.answer)
  end

  def same_faq?(candidate, existing_record)
    return false unless same_numeric_conditions?(candidate, existing_record)

    comparison = {
      candidate: candidate.slice('question', 'answer'),
      existing: { question: existing_record.question, answer: existing_record.answer }
    }
    prompt = Captain::Llm::ConversationFaqPromptsService.same_faq
    faq_match_model = Llm::FeatureRouter.resolve(feature: 'conversation_faq_matching', account: conversation.account)[:model]
    response = ask('faq_match', faq_match_model, prompt, comparison.to_json)

    same_faq = response_object(response.content).fetch('same_faq')
    raise TypeError, 'same_faq must be a boolean' unless [true, false].include?(same_faq)

    same_faq
  rescue JSON::ParserError, KeyError, TypeError, RubyLLM::Error => e
    Rails.logger.error "FAQ match failed: #{e.class.name}"
    raise
  end

  def attach_observation(suggestion, faq, matched_content)
    suggestion.with_lock do
      next unless suggestion.open?
      raise SuggestionChangedError if matched_content && suggestion.slice('question', 'answer') != matched_content

      existing_observation = suggestion.observations.find_by(conversation: conversation)
      next existing_observation if existing_observation

      observation = suggestion.observations.create!(
        conversation: conversation,
        generated_question: faq.fetch('question'),
        generated_answer: faq.fetch('answer'),
        language: faq_language,
        status: :attached
      )
      suggestion.update!(source_count: suggestion.source_count + 1)
      observation
    end
  end

  def discard_observation(faq)
    Captain::FaqObservation.find_or_create_by!(
      conversation: conversation,
      generated_question: faq.fetch('question'),
      generated_answer: faq.fetch('answer'),
      language: faq_language,
      status: :discarded
    )
  end

  def open_suggestions_for_language
    assistant.faq_suggestions.where(account_id: conversation.account_id).open.by_language(faq_language)
  end

  def dismissed_suggestions_for_language
    assistant.faq_suggestions.where(account_id: conversation.account_id).dismissed.by_language(faq_language)
  end

  def approved_faqs
    assistant.responses.approved
  end

  def candidate_text(faq)
    "#{faq.fetch('question')}: #{faq.fetch('answer')}"
  end

  def generate
    response = ask('conversation_faq', model, system_prompt, content)
    parse_generation_response(response.content)
  rescue RubyLLM::Error => e
    Rails.logger.error "FAQ generation failed: #{e.class.name}"
    []
  end

  def ask(stage, selected_model, prompt, input)
    params = {
      span_name: "llm.captain.#{stage}",
      model: selected_model,
      temperature: temperature,
      account_id: conversation.account_id,
      conversation_id: conversation.display_id,
      feature_name: stage == 'faq_match' ? 'conversation_faq_match' : stage,
      messages: [{ role: 'system', content: prompt }, { role: 'user', content: input }],
      metadata: { assistant_id: assistant.id, language: faq_language }
    }
    instrument_llm_call(params) do
      chat(model: selected_model).with_params(response_format: { type: 'json_object' }).with_instructions(prompt).ask(input)
    end
  end

  def system_prompt
    Captain::Llm::ConversationFaqPromptsService.generator(language_name(faq_language))
  end

  def faq_language
    @faq_language ||= self.class.language_for(conversation)
  end

  def language_name(language)
    ISO_639.find(language)&.english_name&.downcase || 'english'
  end

  def valid_pair?(item)
    item.is_a?(Hash) && item.values_at('question', 'answer').all? { |text| text.is_a?(String) && text.present? }
  end

  def response_object(response)
    parsed = response.is_a?(String) ? JSON.parse(sanitize_json_response(response)) : response
    raise TypeError, 'Expected a JSON object' unless parsed.is_a?(Hash)

    parsed
  end

  def parse_generation_response(response)
    return [] if response.nil?

    faqs = response_object(response)['faqs']
    return [] unless faqs.is_a?(Array)

    faqs.select { |item| valid_pair?(item) }.uniq { |item| item.values_at('question', 'answer') }
  rescue JSON::ParserError, TypeError => e
    Rails.logger.error "Error in parsing GPT processed response: #{e.class.name}"
    []
  end
end
