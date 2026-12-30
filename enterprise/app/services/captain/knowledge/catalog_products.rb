class Captain::Knowledge::CatalogProducts
  def initialize(client)
    @client = client
  end

  # Live lookups reuse cached products, hydrating missing details in parallel. A product that takes longer than the
  # optional number of seconds counts as not found.
  def fetch(handles, cached: {}, seconds: nil)
    needed = handles.reject { |h| product_complete?(cached[h]) }
    loaded_map = needed.zip(await(needed.map { |h| in_background { fetch_single_product(h) } }, seconds)).to_h

    handles.filter_map do |handle|
      product = product_complete?(cached[handle]) ? cached[handle] : loaded_map[handle]
      next unless active_product?(product, handle)

      product.deep_dup
    end
  end

  private

  def active_product?(product, handle)
    product.is_a?(Hash) && product['handle'].to_s.casecmp?(handle) &&
      (product['status'].blank? || product['status'].casecmp?('active'))
  end

  def product_complete?(product)
    product.is_a?(Hash) && product['variants'].is_a?(Array) && product['variants'].any?
  end

  # For HTTP-only work. Waiting permits concurrent loads so a background thread can autoload code without deadlocking.
  def in_background(&)
    if defined?(Rails) && Rails.respond_to?(:application) && Rails.application.respond_to?(:executor)
      Thread.new { Rails.application.executor.wrap(&) }
    else
      Thread.new(&)
    end
  end

  def await(threads, seconds)
    if defined?(ActiveSupport::Dependencies) && ActiveSupport::Dependencies.respond_to?(:interlock)
      ActiveSupport::Dependencies.interlock.permit_concurrent_loads { threads.map { |thread| thread.join(seconds)&.value } }
    else
      threads.map { |thread| thread.join(seconds)&.value }
    end
  end

  def fetch_single_product(handle)
    @client.get_product(handle: handle)
  rescue StandardError => e
    Rails.logger.warn("Failed to get product error=#{e.class.name}")
    nil
  end
end
