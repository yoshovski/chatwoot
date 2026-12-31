module Captain::Assistant::LocalizedResponse
  # An answer is recognised reliably once it has a sentence or two.
  ANSWER_LETTERS = 40

  private

  def enforce_reply_locale(run_result)
    policy = Captain::Conversation::CustomerLocale
    locale = run_result.context&.dig(:state, policy::STATE_KEY)
    return unless locale

    output = run_result.output.with_indifferent_access
    parts = Captain::Assistant::ResponseParts.from_response(output)
    output = translate_reply(run_result, parts, locale) if policy.mismatch?(parts.plain_text, locale)
    remove_wrong_language_extras(output, locale)
    run_result.output = output
  end

  # No reply language is set, so the assistant chose one. The button, the form and the follow-up next to its answer take the
  # same. When the answer is too short to tell, the visitor's words, the chat so far and the browser decide.
  def adopt_answer_locale(run_result, customer_message)
    policy = Captain::Conversation::CustomerLocale
    state = run_result.context&.dig(:state)
    return if reply_suggestion? || state.nil? || state[policy::STATE_KEY]

    # With an attachment the message is an object that holds the words.
    text = clear_answer(run_result) || Captain::OpenAiMessageBuilderService.visitor_words(customer_message.try(:text) || customer_message)
    state[policy::STATE_KEY] = policy.resolve(conversation: @conversation, assistant: @assistant, customer_message: text)
  end

  def clear_answer(run_result)
    text = Captain::Assistant::ResponseParts.from_response(run_result.output).plain_text
    text if Captain::Conversation::CustomerLocale.detect(text, letters: ANSWER_LETTERS)
  end

  def remove_wrong_language_extras(output, locale)
    policy = Captain::Conversation::CustomerLocale
    output.delete('welcome') if policy.mismatch?(output['welcome'], locale)
    output.delete('follow_up') if policy.mismatch?(output['follow_up'].to_h['text'], locale)
    output['if_quiet'] = output['if_quiet'].except('text') if policy.mismatch?(output['if_quiet'].to_h['text'], locale)
    suggestions = Array(output['suggested_replies']).flat_map { |item| item.is_a?(Hash) ? item.values : item }
    output['suggested_replies'] = [] if policy.mismatch?(suggestions.join(' '), locale)
  end

  def translate_reply(run_result, parts, locale)
    output = response_rewriter.rewrite(run_result, response_parts: parts, locale: locale).output
    return output unless Captain::Conversation::CustomerLocale.mismatch?(Captain::Assistant::ResponseParts.from_response(output).plain_text, locale)

    localized_reply_failure(run_result, locale)
  rescue StandardError => e
    Rails.logger.warn "[Captain][ReplyLocale] translation_failed assistant_id=#{@assistant.id} error=#{e.class.name}"
    localized_reply_failure(run_result, locale)
  end

  def localized_reply_failure(run_result, locale)
    text = Captain::Conversation::CustomerLocale.available_text('captain.reply_languages.retry', locale: locale, assistant: @assistant)
    run_result.context[:state][:reply_language_unavailable] = true unless text
    run_result.output.with_indifferent_access.except('welcome', 'follow_up', 'if_quiet', 'suggested_replies', 'show_contact_form').merge(
      'response_parts' => [{ 'text' => text.to_s, 'citation_indexes' => [] }], 'response' => text.to_s, 'reply_replaced' => true
    )
  end
end
