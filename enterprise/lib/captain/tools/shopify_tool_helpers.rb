# frozen_string_literal: true

module Captain::Tools::ShopifyToolHelpers
  def shopify_hook
    @assistant.account.hooks.find_by(app_id: 'shopify')
  end

  def shopify_sat_client
    return nil unless Shopify::FeatureGate.workspace_enabled?(@assistant.account)

    hook = shopify_hook
    return nil unless hook&.shopify_connected? && hook.shopify_tool_key.present?

    hook.shopify_sat_client
  end

  def hide_stock?
    Captain::ReplyPolicy.new(@assistant).hide_stock? || shopify_hook&.settings&.dig('hide_stock') == true ||
      @assistant.account.custom_attributes&.dig('hide_stock') == true
  end

  def sanitize_product_stock!(product)
    return product unless product.is_a?(Hash)

    policy = Captain::ReplyPolicy.new(@assistant)
    variants = Array(product['variants']).grep(Hash)
    if policy.hide_prices?
      product.except!('price', 'price_range', 'compare_at_price')
      variants.each { |variant| variant.except!('price', 'compare_at_price') }
    end
    product.except!('product_url', 'image_url') if policy.hide_links?
    [product, *variants].each { |item| item.except!('available', 'stock', 'inventory') } if hide_stock?
    product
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

  def record_product_handles(tool_context, handles)
    clean_handles = sanitize_handles(handles)
    return if clean_handles.blank? || tool_context&.state.nil?

    tool_context.state[:product_handles] = (Array(tool_context.state[:product_handles]) | clean_handles)
    tool_context.state[Captain::Assistant::PRODUCT_HANDLES_STATE_KEY] = (
      Array(tool_context.state[Captain::Assistant::PRODUCT_HANDLES_STATE_KEY]) | clean_handles
    )
  end

  def cache_products(tool_context, products)
    return if tool_context&.state.nil?

    cached = tool_context.state[Captain::Assistant::PRODUCT_CACHE_STATE_KEY] ||= {}
    Array(products).select { |p| p.is_a?(Hash) && p['handle'].present? }.each do |p|
      cached[p['handle'].to_s.strip.downcase] = p
    end
    tool_context.state[:cached_products] = cached
  end

  def sanitize_handles(handles)
    Array(handles).compact.map(&:to_s).map(&:strip).reject(&:blank?)
  end
end
