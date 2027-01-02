# Answers knowledge searches for an eval case from its fixture documents instead of Dify, in this process only.
# Direct-route searches run on other threads with their own database connection, which cannot see the case's
# uncommitted records, so the passages are built up front from the documents held in memory.
module Captain::Evals::KnowledgeStub
  TOP_PASSAGES = 6
  DATASET_ID = 'eval-fixture'.freeze
  PRODUCT_KINDS = %w[catalog product].freeze
  WEAK_SCORE = 0.1
  @documents = Concurrent::Map.new

  module SearchOverride
    def search(query, kinds: nil)
      Captain::Evals::KnowledgeStub.registered?(@assistant.id) ? search_prepared(query, kinds: kinds) : super
    end

    def search_prepared(query, kinds: nil)
      return super unless Captain::Evals::KnowledgeStub.registered?(@assistant.id)

      Captain::Evals::KnowledgeStub.passages(@assistant.id, query, kinds: kinds)
    end
  end

  # The fixture documents stand in for a provisioned Dify knowledge base.
  module AccountOverride
    def dify_knowledge_enabled? = Captain::Evals::KnowledgeStub.account?(id) || super
  end

  module AssistantOverride
    def ensure_dify_datasets!
      super unless Captain::Evals::KnowledgeStub.registered?(id)
    end
  end

  class << self
    def install!
      Captain::Knowledge::Search.prepend(SearchOverride)
      Account.prepend(AccountOverride)
      Captain::Assistant.prepend(AssistantOverride)
    end

    # products: a shop's catalogue is searched together with its pages, as in production.
    # foreign: the visitor writes another language than the pages.
    def register(assistant, documents, products: [], foreign: false)
      @documents[assistant.id] = { account_id: assistant.account_id, documents: documents, products: products, foreign: foreign }
    end

    def clear = @documents.clear

    # Chats that run side by side end one by one.
    def release(assistant_id) = @documents.delete(assistant_id)

    def registered?(assistant_id) = @documents.key?(assistant_id)

    def account?(account_id) = @documents.values.any? { |entry| entry[:account_id] == account_id }

    # Ranks the pages and products by the share of query words they contain, like a small keyword search. Production searches by
    # meaning and also finds a page for words of another language, so a foreign query without a match gets all pages, marked as weak.
    def passages(assistant_id, query, kinds: nil)
      terms = words(query)
      return [] if terms.empty?

      entry = @documents.fetch(assistant_id)
      pages = pages_of(entry, kinds)
      found = (ranked(pages, terms) + ranked(products_of(entry, kinds), terms)).sort_by { |passage| -passage.score }
      found.empty? && entry[:foreign] ? weak(pages) : found
    end

    private

    def pages_of(entry, kinds)
      kinds && (kinds - PRODUCT_KINDS).empty? ? [] : entry[:documents].map { |document| page_passage(document) }
    end

    def products_of(entry, kinds)
      kinds && !kinds.intersect?(PRODUCT_KINDS) ? [] : entry[:products].map { |product| product_passage(product) }
    end

    def ranked(passages, terms)
      passages.each { |passage| passage.score = (terms & words("#{passage.title} #{passage.content}")).size.fdiv(terms.size).round(3) }
      passages.select { |passage| passage.score.positive? }.sort_by { |passage| -passage.score }.first(TOP_PASSAGES)
    end

    def weak(passages) = passages.first(TOP_PASSAGES).each { |passage| passage.score = WEAK_SCORE }

    def page_passage(document)
      Captain::Knowledge::Search::Passage.new(
        kind: 'document', title: document.name, content: document.content, record: document,
        document_id: "eval-#{document.id}", dataset_id: DATASET_ID, source_url: document.external_link
      )
    end

    # Like a synced Shopify product, which is titled by its handle and has no record of its own.
    def product_passage(product)
      content = "# #{product['title']}\nProduct handle: #{product['handle']}\nProduct type: #{product['product_type']}\n\n" \
                "## Product description\n#{product['description'].squish}"
      Captain::Knowledge::Search::Passage.new(
        kind: 'product', title: product['handle'], content: content, handle: product['handle'],
        document_id: "eval-#{product['handle']}", dataset_id: DATASET_ID, source_url: product['product_url']
      )
    end

    def words(text)
      text.to_s.downcase.scan(/[[:alnum:]]+/).select { |word| word.length > 2 } - Captain::Knowledge::Search::QUERY_FILLER
    end
  end
end
