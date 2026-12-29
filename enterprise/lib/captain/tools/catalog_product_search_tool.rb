# frozen_string_literal: true

class Captain::Tools::CatalogProductSearchTool < Captain::Tools::BasePublicTool
  include Captain::Tools::ShopifyToolHelpers
  include Captain::Tools::SourceIndexing

  description 'Search active products in the Shopify catalog for product discovery, recommendations, live prices and links, or "do you sell X". ' \
              'Keep exact variants in the query; ask for at most 3 products, or 5 for a broad category or need. ' \
              'For an item subtotal with known handles, use e.g. "2 x handle:pine, 3 x handle:oak" (2 to 3 distinct items).'
  param :query, type: 'string', desc: 'The product name, SKU or a few key words, such as "a phone case" or "model X200 battery"'
  param :limit, type: 'integer', desc: 'Maximum number of products to return (default: 3, at most 10)', required: false

  def perform(tool_context, query:, limit: 3)
    client = shopify_sat_client
    unless client && @assistant.shopify_catalog_tools_available?
      return failure_result('Shopify is not connected for this account', tool_context.state)
    end

    tool_context.state[:verified_catalog_handles] ||= []
    log_tool_usage('searching_products')
    return basket_result(tool_context, client, query) if query.include?(',') && query.match?(/handle\s*:/i)

    single_result(tool_context, client, query, limit)
  rescue ShopifyAgentTools::Client::Error, Captain::Knowledge::Search::Error, Faraday::Error, Timeout::Error => e
    Rails.logger.warn "Captain catalog search failed error=#{e.class.name}"
    'Catalog search unavailable. Do not infer price, availability or that a product does not exist.'
  end

  def active?
    @assistant.shopify_catalog_tools_available?
  end

  private

  def single_result(tool_context, client, query, limit)
    quantity = query.strip[/\A([1-9]\d{0,2})\s*[x×]\s+/i, 1]
    query = query.strip.sub(/\A[1-9]\d{0,2}\s*[x×]\s+/i, '')
    products = matching_products(tool_context, client, query, limit)
    return products if products.is_a?(String)

    tool_context.state[:verified_catalog_handles] |= products.pluck('handle')
    result = process_found_products(tool_context, products)
    subtotal = Captain::Knowledge::CatalogMatch.subtotal(products, quantity)
    subtotal ? "#{result}\n#{subtotal}" : result
  end

  def basket_result(tool_context, client, query)
    basket = Captain::Knowledge::CatalogBasket.new(query)
    return 'Ask for two or three distinct exact handles and their quantities.' unless basket.valid?
    return 'A subtotal is unavailable under the store policy.' if Captain::ReplyPolicy.new(@assistant).hide_prices? || hide_stock?

    Captain::Conversation::AutomationGuard.current&.research!
    products = Captain::Knowledge::CatalogProducts.new(client).fetch(basket.handles)
    subtotal = basket.subtotal(products)
    return 'Cannot verify every line in one currency. Do not quote a total or infer availability.' unless subtotal

    tool_context.state[:verified_catalog_handles] |= basket.handles
    "#{process_found_products(tool_context, products)}\n#{subtotal}"
  end

  def matching_products(tool_context, client, query, limit)
    identifier = query.strip[/\A(sku|id|handle)\s*:/i, 1]
    query, handles = candidates(client, query, limit)
    return no_results(tool_context, "No products found matching: #{query}") if handles.empty?

    cached = tool_context.state[Captain::Assistant::PRODUCT_CACHE_STATE_KEY] || {}
    products = Captain::Knowledge::CatalogProducts.new(client).fetch(handles, cached: cached)
    return no_results(tool_context, 'Live product data unavailable. Stock and price are unknown. Do not offer a purchase.') if products.empty?

    selected = Captain::Knowledge::CatalogMatch.new(query).select(products, identifier: identifier).take(normalize_limit(limit))
    record_product_search_stats(tool_context, active_products_count(selected))
    selected.presence || 'No verified matching product. Ask for the exact model or variant.'
  end

  def no_results(tool_context, message)
    record_product_search_stats(tool_context, 0)
    message
  end

  # Explicit identifiers are scoped to this shop. Never replace a missing SKU with a semantic neighbour.
  def candidates(client, query, limit)
    match = query.strip.match(/\A(sku|handle|id)\s*:\s*([a-z0-9][a-z0-9_.-]{0,127})\z/i)
    return [query, resolve_search_handles(query, limit)] unless match

    value = match[2]
    return [value, [value.downcase]] if match[1].casecmp?('handle')

    products = client.search_products(query: value, limit: 5)
    handles = Array(products&.dig('products')).grep(Hash).pluck('handle').compact.grep(/\A[a-z0-9][a-z0-9_-]*\z/i)
    [value, handles.uniq(&:downcase).take(5)]
  end

  def resolve_search_handles(query, limit)
    semantic_matches = fetch_semantic_matches(query)
    all_handles = semantic_matches.map { |handle| handle.to_s.strip }.uniq(&:downcase)
    all_handles.select! { |handle| handle.match?(/\A[a-z0-9][a-z0-9_-]*\z/i) }
    exact = all_handles.find { |handle| handle.casecmp?(query.strip) }
    return [exact] if exact

    all_handles.take([normalize_limit(limit) * 2, 10].min)
  end

  def process_found_products(tool_context, products)
    products.each { |product| sanitize_product_stock!(product) }
    returned_handles = products.filter_map { |product| product['handle'] }
    record_product_handles(tool_context, returned_handles)
    cache_products(tool_context, products)
    log_tool_usage('found_products', { count: products.size })
    format_products(tool_context, products)
  end

  def record_product_search_stats(tool_context, count)
    return if tool_context&.state.nil?

    stats = tool_context.state[Captain::Assistant::PRODUCT_SEARCH_STATS_STATE_KEY] ||= { searches: 0, results: 0 }
    stats[:searches] += 1
    stats[:results] += count
    tool_context.state[Captain::Assistant::PRODUCT_SEARCH_STATS_STATE_KEY] = stats
  end

  def active_products_count(products)
    products.count { |p| p['handle'].present? && p['available'] != false }
  end

  def normalize_limit(limit)
    limit_val = limit.presence&.to_i || 3
    limit_val = 3 if limit_val < 1
    [limit_val, 10].min
  end

  def fetch_semantic_matches(query)
    passages = Captain::Knowledge::Search.new(@assistant).search(query, kinds: %w[catalog product])
    passages.filter_map { |passage| extract_handle(passage) }
  end

  def extract_handle(passage)
    handle_from_attributes(passage) || handle_from_content(passage) || handle_from_title(passage)
  end

  def handle_from_attributes(passage)
    handle = passage.handle if passage.respond_to?(:handle)
    if handle.blank? && passage.respond_to?(:metadata) && passage.metadata.is_a?(Hash)
      handle = passage.metadata['handle'] || passage.metadata['product_handle']
    end
    handle.to_s.strip.downcase.presence
  end

  def handle_from_content(passage)
    content = passage.respond_to?(:content) ? passage.content.to_s : ''
    match = content.match(/^\s*(?:-\s*)?Product handle:\s*([a-z0-9][a-z0-9_-]*)\s*$/i)
    match ? match[1].strip.downcase : nil
  end

  def handle_from_title(passage)
    title = passage.respond_to?(:title) ? passage.title.to_s : ''
    cleaned = title.sub(/\.(md|txt|json|html?|pdf|docx?|csv)\z/i, '').strip
    cleaned.downcase if cleaned.present? && cleaned.exclude?(' ')
  end

  def format_products(tool_context, products)
    products.map do |product|
      format_single_product(tool_context, product)
    end.join("\n\n---\n\n")
  end

  def format_single_product(tool_context, product)
    lines = build_product_lines(product)
    append_availability_and_variants!(lines, product)
    append_source_index!(tool_context, lines, product)
    Captain::ReplyPolicy.new(@assistant).redact(lines.join("\n"))
  end

  def build_product_lines(product)
    lines = ["Product: #{product['title']}"]
    lines << "Handle: #{product['handle']}" if product['handle'].present?
    lines << "Description: #{product['description']}" if product['description'].present?
    lines << "Product URL: #{product['product_url']}" if product['product_url'].present?
    lines << "Image URL: #{product['image_url']}" if product['image_url'].present?
    lines
  end

  def append_source_index!(tool_context, lines, product)
    return if product['handle'].blank?

    detail = { kind: 'product', title: product['title'], excerpt: source_excerpt(product['description']), url: product['product_url'] }
    lines << "Source index: #{source_index_for(tool_context, "product:#{product['handle']}", detail)}"
  end

  def append_availability_and_variants!(lines, product)
    lines << "Available: #{product['available']}" if !hide_stock? && product.key?('available')

    variants = product['variants']
    if variants.present?
      variant_lines = variants.map { |v| format_variant(v) }
      lines << "Variants:\n#{variant_lines.join("\n")}"
    elsif product['price'].present? && product['currency'].present?
      lines << "Price: #{product['price']} #{product['currency']}"
    end
  end

  def format_variant(variant)
    info = "  - #{variant['title']}"
    if variant['price'].present? && variant['currency'].present? && !Captain::ReplyPolicy.new(@assistant).hide_prices?
      info += ": #{variant['price']} #{variant['currency']}"
    end
    info += " (SKU: #{variant['sku']})" if variant['sku'].present?
    info += " [Available: #{variant['available']}]" if !hide_stock? && variant.key?('available')
    info
  end
end
