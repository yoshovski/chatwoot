# Runs the searches an answer will need before the action agent starts, side by side. Otherwise the agent spends one model
# turn on asking for each search and waits for them one after the other.
class Captain::Assistant::PrefetchedEvidence
  KNOWLEDGE_SECONDS = 3

  # Off until the eval suite has compared answers with and without it.
  def self.enabled? = ENV.fetch('CAPTAIN_ACTION_PREFETCH', 'off') == 'on'

  def initialize(assistant)
    @assistant = assistant
  end

  # lookup: { 'knowledge' => query, 'catalog' => query } from the intent router, either may be missing. Always nil: the
  # agent still writes the answer, and without results it searches itself, as before.
  def add_to(context, lookup)
    return if lookup.blank?

    Captain::Assistant::TieredLlmClient.measure('prefetch', @assistant) do
      evidence = search(Agents::ToolContext.new(run_context: Agents::RunContext.new(context)), lookup)
      context[:state][:prefetched_evidence] = evidence if evidence.present?
    end
    nil
  rescue StandardError => e
    Rails.logger.warn "[Captain][Prefetch] error=#{e.class.name}"
    nil
  end

  private

  # Both searches number their sources in the shared state, so the knowledge results are written once the catalog is done.
  def search(tool_context, lookup)
    faq = Captain::Tools::FaqLookupTool.new(@assistant)
    # The session record counts an unanswered search as a gap in the knowledge base.
    tool_context.state[:knowledge_searched] = true if lookup['knowledge']
    knowledge = faq.search_ahead(lookup['knowledge']) if lookup['knowledge']
    catalog = catalog_results(tool_context, lookup['catalog']) if lookup['catalog']
    knowledge = knowledge_results(faq, tool_context, knowledge, lookup['knowledge']) if knowledge
    [catalog, knowledge].compact_blank.join("\n\n")
  end

  def catalog_results(tool_context, query)
    return unless @assistant.shopify_catalog_tools_available?

    "Product search for \"#{query}\":\n#{Captain::Tools::CatalogProductSearchTool.new(@assistant).perform(tool_context, query: query, limit: 5)}"
  end

  def knowledge_results(faq, tool_context, future, query)
    return unless future.wait(KNOWLEDGE_SECONDS) && future.fulfilled?

    text = Captain::ReplyPolicy.new(@assistant).redact(faq.present(tool_context, future.value!, [query]))
    "Knowledge search for \"#{query}\":\n#{text}"
  end
end
