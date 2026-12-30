# Semantic search supplies candidates. Only the connected store establishes the
# item, variant, stock and currency. Do not treat an accessory as the base model.
class Captain::Knowledge::CatalogMatch
  GENERIC = %w[a an the do you have sell for with price buy stock in available show me want find please looking model product products
               is it of and how much are does cost what which can i need hay en de el la precio disponible
               please tell about any your some den die der das suche für un una per del para los las quiero].freeze
  TYPES = %w[battery charger adapter cable case accessory replacement kit bundle pack].freeze
  PARTS = (TYPES - %w[kit bundle pack]).freeze
  OPTIONS = %w[red blue green black white yellow grey gray silver gold small medium large xl xxl].freeze

  # Only quote a single, priced variant. A subtotal never asserts a promotion, shipping or taxes.
  def self.subtotal(products, quantity)
    quote = line_item(products, quantity)
    return unless quote

    amount, currency = quote
    "Item subtotal for #{quantity}: #{amount.to_s('F')} #{currency} (before discounts, delivery and tax)"
  end

  def self.line_item(products, quantity)
    return unless quantity.to_s.match?(/\A[1-9]\d{0,2}\z/) && products.one?

    variant = sole_variant(products.first)
    return unless variant

    currency = variant['currency'].to_s
    return unless currency.match?(/\A[A-Z]{3}\z/) && variant['price'].to_s.match?(/\A\d{1,12}(?:\.\d{1,4})?\z/)

    [BigDecimal(variant['price'].to_s) * quantity.to_i, currency]
  end

  def self.sole_variant(product)
    variants = product['variants']
    variants.first if variants.is_a?(Array) && variants.one? && variants.first.is_a?(Hash)
  end

  def initialize(query)
    @query = query.to_s.strip.downcase
    @terms = tokens(@query, ignore: GENERIC)
  end

  def select(products, identifier: nil)
    exact = products.filter_map { |product| exact_match(product, identifier&.downcase) }
    return exact.one? ? exact : [] if identifier

    return exact if exact.any?

    products.filter_map { |product| relevant(product) }
  end

  # "P40", "PN-40" or a long article number. "8 hectares", "5l" and "20 m2" are part of a need.
  MODEL = /(?!m[23]\b)\p{L}-?\d|\d{5,}/

  # A need such as "warm jacket for skiing" rarely repeats the words of a title, so the semantic order stands. A named
  # model, SKU or part never gets a neighbour instead, and a part is never offered for the product itself.
  def closest(products)
    return [] if @terms.empty? || @query.match?(MODEL) || @terms.intersect?(TYPES)

    products.reject do |product|
      title = tokens(product.values_at('title', 'handle', 'product_type').join(' '))
      title.intersect?(PARTS) || other_model?(title)
    end
  end

  private

  # "Ridge 3" is not "Ridge 2": the title has the word before the number, but another number.
  def other_model?(title)
    @query.scan(/(\p{L}+) (\d+)\b/).any? { |word, number| title.intersect?(tokens(word)) && title.exclude?(number) }
  end

  def exact_match(product, identifier)
    return product if identifier != 'sku' && product_id_match?(product, identifier)
    return unless [nil, 'sku'].include?(identifier)

    return if @query.blank?

    matches = variants(product).select { |v| v['sku'].to_s.casecmp?(@query) }
    narrow(product, matches) if matches.one?
  end

  def product_id_match?(product, identifier)
    keys = identifier ? [identifier] : %w[id handle]
    product.values_at(*keys).compact.any? { |id| id.to_s.casecmp?(@query) }
  end

  def relevant(product)
    title = tokens(product.values_at('title', 'handle', 'product_type').join(' '))
    return if (title & TYPES).sort != (@terms & TYPES).sort
    return unless title.intersect?(@terms - OPTIONS)

    # A model number or category alone cannot excuse a different requested item.
    # All remaining terms must occur together on the same variant.
    missing = @terms - title
    return product if missing.empty?

    matches = variants(product).select { |variant| (missing - tokens(variant.values_at('title', 'sku').join(' '))).empty? }
    narrow(product, matches) if matches.any?
  end

  def variants(product) = Array(product['variants']).grep(Hash)

  def narrow(product, matches)
    selected = product.except('price', 'available').merge('variants' => matches)
    selected['available'] = matches.first['available'] if matches.one? && matches.first.key?('available')
    selected
  end

  def tokens(text, ignore: [])
    (text.downcase.scan(/[[:alnum:]]+/) - ignore).map do |token|
      next token if token.match?(/\d/)

      token.sub(/ies\z/, 'y').sub(/(ch|sh|ss|x|z)es\z/, '\1').sub(/(?<!s)s\z/, '')
    end.uniq
  end
end
