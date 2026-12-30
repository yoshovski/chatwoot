# What the page the visitor has open is about, from our own data: the product in the connected store, or the saved copy of
# the page in the knowledge base. The browser only tells which page it is; its title and address prove nothing.
class Captain::Assistant::PageFacts
  include Captain::Tools::ShopifyToolHelpers
  include Captain::Tools::SourceIndexing

  # /products/<handle>, also below a language and a collection: /en-gb/collections/tents/products/ridge-2
  PRODUCT_PATH = %r{\A(?:/[a-z]{2,3}(?:-[a-z0-9]{2,4})?)?(?:/collections/[^/]+)?/products/([a-z0-9][a-z0-9_-]*)/?\z}i
  LOOKUP_SECONDS = 1.5
  FOUND_FOR = 5.minutes
  MISSING_FOR = 1.minute
  DESCRIPTION_CHARS = 600
  DOCUMENT_CHARS = 1000
  MAX_VARIANTS = 12
  Context = Struct.new(:state)

  def initialize(assistant, conversation, responding_to_message_id)
    @assistant = assistant
    @conversation = conversation
    @responding_to_message_id = responding_to_message_id
  end

  # Without facts the reply still works, so a failing store or an odd address never stops it.
  def add_to(state)
    page = Widget::WebsiteActivity.page_at(state[:website_activity].to_h, written_at)
    return if page.nil?

    state[:website_activity] = state[:website_activity].merge('current_page' => page)
    @uri = URI.parse(page['url'])
    facts = product_facts(state, page) || document_facts(state)
    state[:page_facts] = facts.merge(text: Captain::ReplyPolicy.new(@assistant).redact(facts[:text])) if facts
  rescue StandardError => e
    Rails.logger.warn "[Captain][PageFacts] error=#{e.class.name}"
  end

  private

  # The visitor may have moved on since; the question is about the page they wrote it on.
  def written_at
    @conversation.messages.incoming.find_by(id: @responding_to_message_id)&.created_at || Time.current
  end

  def product_facts(state, page)
    handle = @uri.path[PRODUCT_PATH, 1]&.downcase
    return unless handle && @assistant.shopify_catalog_tools_available? && store_page?

    product = store_product(handle)
    return if product.blank?

    sanitize_product_stock!(product)
    (state[Captain::Assistant::PRODUCT_CACHE_STATE_KEY] ||= {})[handle] = product
    detail = { kind: 'product', title: product['title'], excerpt: source_excerpt(product['description']), url: product['product_url'] }
    { text: product_text(product, page['variant']), **source(state, "product:#{handle}", detail) }
  end

  def store_page?
    hosts = @assistant.shopify_store_base_urls.map { |url| bare_host(URI.parse(url).host) }
    hosts.include?(bare_host(@uri.host))
  end

  def bare_host(host) = host.to_s.downcase.delete_prefix('www.')

  def store_product(handle)
    key = "captain/page_product/#{shopify_hook.id}/#{handle}"
    cached = Rails.cache.read(key)
    return cached.deep_dup if cached

    product = Captain::Knowledge::CatalogProducts.new(shopify_sat_client).fetch([handle], seconds: LOOKUP_SECONDS).first
    Rails.cache.write(key, product || {}, expires_in: product ? FOUND_FOR : MISSING_FOR)
    product&.deep_dup
  end

  def product_text(product, variant_id)
    variants = Array(product['variants'])
    selected = variants.find { |variant| variant_id && variant['id'].to_s[/\d+\z/] == variant_id }
    lines = ["Product: #{product['title']}", "Handle: #{product['handle']}"]
    lines << "Description: #{plain(product['description'], DESCRIPTION_CHARS)}" if product['description'].present?
    lines << "Selected on the page:\n#{format_variant(selected)}" if selected
    append_availability_and_variants!(lines, product.merge('variants' => variants.first(MAX_VARIANTS)))
    lines << "#{variants.size - MAX_VARIANTS} more variants are not listed here." if variants.size > MAX_VARIANTS
    lines.join("\n")
  end

  def plain(html, length) = ActionController::Base.helpers.strip_tags(html.to_s).squish.truncate(length)

  def document_facts(state)
    return if @uri.path.in?(['', '/'])

    id = @assistant.documents.enabled.available.where(external_link: document_links).pick(:id)
    document = Captain::Knowledge::CitationSources.new(@assistant).source_document("doc:#{id}") if id
    return if document.nil? || document.content.blank?

    detail = { kind: 'document', title: document.name, excerpt: source_excerpt(document.content), url: document.customer_visible_source_url }
    text = "Page: #{document.name}\n#{document.content.squish.truncate(DOCUMENT_CHARS)}"
    { text: text, **source(state, "doc:#{document.id}", detail) }
  end

  def document_links
    link = @uri.to_s.delete_suffix('/')
    other = link.include?('://www.') ? link.sub('://www.', '://') : link.sub('://', '://www.')
    [link, other]
  end

  # Listed as a source only when the reply uses it.
  def source(state, reference, detail)
    { kind: detail[:kind], title: detail[:title], source_index: source_index_for(Context.new(state), reference, detail.merge(low_relevance: true)) }
  end
end
