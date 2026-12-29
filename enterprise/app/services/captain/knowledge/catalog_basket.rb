# A read-only subtotal. Never infer a variant, exchange rate, promotion or destination.
class Captain::Knowledge::CatalogBasket
  ITEM = /\A([1-9]\d{0,2})\s*[x×]\s+handle:\s*([a-z0-9][a-z0-9_-]{0,127})\z/i

  def initialize(query)
    @lines = query.split(',', 4).map { |part| ITEM.match(part.strip) }
  end

  def valid?
    @lines.size.between?(2, 3) && @lines.all? && handles.uniq.size == @lines.size
  end

  def handles
    @lines.map { |match| match[2].downcase }
  end

  def subtotal(products)
    return unless valid? && products.size == @lines.size

    quotes = products.map.with_index { |product, index| quote(product, index) }
    return unless quotes.all? && quotes.map(&:last).uniq.one?

    format_subtotal(quotes)
  end

  private

  def format_subtotal(quotes)
    total = quotes.sum(&:first)
    quantities = @lines.map { |match| "#{match[1]} × #{match[2]}" }.join(', ')
    "Item subtotal for #{quantities}: #{total.to_s('F')} #{quotes.first.last} (before discounts, delivery and tax). " \
      'Quantity on hand has not been verified.'
  end

  def quote(product, index)
    return unless product['handle'].to_s.casecmp?(@lines[index][2])
    return if product['available'] == false

    line = Captain::Knowledge::CatalogMatch.line_item([product], @lines[index][1])
    line if line && product['variants'].first['available'] == true
  end
end
