# A small invented shop catalogue for eval chats, in this process only: the product search and the product cards read it
# instead of Shopify and the product index. The products come from `business.catalog` of a suite.
module Captain::Evals::CatalogStub
  MAX_MATCHES = 10
  @shops = Concurrent::Map.new

  # Answers like ShopifyAgentTools::Client, from memory.
  class Client
    def initialize(products) = @products = products

    def search_products(query:, limit: 5) = { 'products' => ranked(query).first(limit) }

    # The product types as collections, like the categories of a shop.
    def browse_catalog(query: nil, limit: 10)
      types = (query.present? ? ranked(query) : @products).group_by { |product| product['product_type'] }
      collections = types.map { |type, items| { 'title' => type, 'handle' => type.parameterize, 'product_count' => items.size } }
      { 'collections' => collections.first(limit) }
    end

    def get_product(handle:) = @products.find { |product| product['handle'].casecmp?(handle) }&.deep_dup

    def get_inventory(handle:)
      get_product(handle: handle)&.slice('handle', 'available')
    end

    # Products that share the most words with the query, like a small keyword search.
    def ranked(query)
      terms = words(query)
      scored = @products.map do |product|
        [product, (terms & words(product.values_at('title', 'description', 'product_type', 'tags').join(' '))).size]
      end
      scored.select { |_product, score| score.positive? }.sort_by { |_product, score| -score }.map(&:first)
    end

    private

    def words(text) = text.to_s.downcase.scan(/[[:alnum:]]+/).select { |word| word.length > 2 }.map { |word| word.delete_suffix('s') }.uniq
  end

  module AssistantOverride
    def shopify_catalog_tools_available? = Captain::Evals::CatalogStub.client(self).present? || super
  end

  module ClientOverride
    private

    def shopify_sat_client = Captain::Evals::CatalogStub.client(@assistant) || super
  end

  module SearchOverride
    private

    def fetch_semantic_matches(query)
      client = Captain::Evals::CatalogStub.client(@assistant)
      client ? client.ranked(query).first(MAX_MATCHES).pluck('handle') : super
    end
  end

  class << self
    def install!
      Captain::Assistant.prepend(AssistantOverride)
      [Captain::Tools::CatalogProductSearchTool, Captain::Tools::BrowseCatalogTool,
       Captain::Conversation::ProductCardsBuilder].each { |klass| klass.prepend(ClientOverride) }
      Captain::Tools::CatalogProductSearchTool.prepend(SearchOverride)
    end

    def register(assistant, products) = (@shops[assistant.id] = Client.new(products.map { |product| complete(product) }))
    def client(assistant) = (@shops[assistant.id] unless @shops.empty?)
    def release(assistant_id) = @shops.delete(assistant_id)

    # The suite names what differs between products; the rest looks like an active Shopify product with one variant.
    def complete(product)
      price = product.slice('price', 'currency')
      { 'status' => 'active', 'available' => true, 'currency' => 'USD', 'product_url' => "https://shop.test/products/#{product['handle']}",
        'variants' => [{ 'title' => 'Default Title', 'sku' => product['handle'].upcase, 'available' => product.fetch('available', true),
                         'currency' => 'USD', **price }] }.merge(product)
    end
  end
end
