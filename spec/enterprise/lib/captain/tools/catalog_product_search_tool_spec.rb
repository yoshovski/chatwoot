# frozen_string_literal: true

require 'rails_helper'
require 'active_support/all'
require 'webmock/rspec'

module Captain; end
module Captain::Tools; end
module Captain::Knowledge; end

unless defined?(Captain::Assistant::CITATION_SOURCES_STATE_KEY)
  class Captain::Assistant
    CITATION_SOURCES_STATE_KEY = :captain_v2_citation_sources
    CITATION_DETAILS_STATE_KEY = :captain_v2_citation_details
    PRODUCT_HANDLES_STATE_KEY = :captain_v2_product_handles
    PRODUCT_SEARCH_STATS_STATE_KEY = :captain_v2_product_search_stats
    PRODUCT_CACHE_STATE_KEY = :captain_v2_product_cache
  end
end

require_relative '../../../../../enterprise/lib/captain/tools/execution_tracing'
require_relative '../../../../../enterprise/lib/captain/tools/base_public_tool'
require_relative '../../../../../enterprise/lib/captain/tools/shopify_tool_helpers'
require_relative '../../../../../enterprise/lib/captain/tools/source_indexing'
require_relative '../../../../../enterprise/lib/captain/tools/catalog_product_search_tool'
require_relative '../../../../../enterprise/app/services/captain/knowledge/search_tracing'
require_relative '../../../../../enterprise/app/services/captain/knowledge/search'

# rubocop:disable RSpec/VerifiedDoubles
RSpec.describe Captain::Tools::CatalogProductSearchTool do
  let(:account_custom_attributes) { {} }
  let(:account_name) { 'Standard Store' }
  let(:account) do
    double(
      'Account',
      id: 1,
      name: account_name,
      custom_attributes: account_custom_attributes,
      hooks: hooks_relation,
      feature_enabled?: true
    )
  end
  let(:hooks_relation) { double('hooks_relation') }
  let(:assistant_config) { { 'feature_citation' => true } }
  let(:assistant) do
    double(
      'Captain::Assistant',
      account: account,
      account_id: 1,
      config: assistant_config,
      citations_enabled?: true,
      shopify_catalog_tools_available?: true
    )
  end
  let(:tool) { described_class.new(assistant) }
  let(:tool_context) { Struct.new(:state).new({}) }
  let(:hook_settings) do
    {
      'state' => 'connected',
      'encrypted_tool_key' => 'sat_tool_key_123',
      'catalog_dataset_id' => 'ds-catalog-1',
      'catalog_sync_enabled' => true
    }
  end
  let(:hook) do
    double(
      'Integrations::Hook',
      app_id: 'shopify',
      shopify?: true,
      shopify_connected?: true,
      shopify_tool_key: 'sat_tool_key_123',
      shopify_sat_client: sat_client,
      reference_id: 'test-store.myshopify.com',
      settings: hook_settings
    )
  end
  let(:sat_client) { double('ShopifyAgentTools::Client') }

  before do
    allow(Shopify::FeatureGate).to receive(:workspace_enabled?).and_return(true)
    allow(hooks_relation).to receive(:find_by).with(app_id: 'shopify').and_return(hook)
    allow(tool).to receive(:log_tool_usage)
  end

  describe '#description and #parameters' do
    it 'has description and expected params' do
      expect(tool.description).to include('Search active products in the Shopify catalog')
      expect(tool.parameters).to have_key(:query)
      expect(tool.parameters).to have_key(:limit)
    end
  end

  describe '#active?' do
    it 'returns true when Shopify tools are available' do
      expect(tool.active?).to be true
    end

    it 'returns false when assistant reports tools not available' do
      allow(assistant).to receive(:shopify_catalog_tools_available?).and_return(false)
      expect(tool.active?).to be false
    end
  end

  describe '#perform' do
    let(:knowledge_search) { double('Captain::Knowledge::Search') }
    let(:product_hit) do
      {
        'id' => 'gid://shopify/Product/1',
        'handle' => 'agras-t40',
        'title' => 'DJI Agras T40 Spraying Drone',
        'description' => 'Flagship agricultural spraying drone',
        'product_url' => 'https://test-store.myshopify.com/products/agras-t40',
        'image_url' => 'https://cdn.shopify.com/t40.jpg',
        'available' => true,
        'variants' => [
          { 'id' => 'v1', 'title' => 'Standard', 'sku' => 'T40-STD', 'price' => '19999.00', 'currency' => 'EUR', 'available' => true }
        ]
      }
    end

    let(:passage) do
      Captain::Knowledge::Search::Passage.new(
        kind: 'catalog',
        title: 'DJI Agras T40',
        content: "Product handle: agras-t40\nSpraying drone for fields",
        score: 0.92,
        handle: 'agras-t40',
        dataset_id: 'ds-catalog-1'
      )
    end

    before do
      allow(Captain::Knowledge::Search).to receive(:new).with(assistant).and_return(knowledge_search)
      allow(sat_client).to receive(:get_product).with(handle: 'agras-t40').and_return(product_hit)
    end

    it 'uses fresh prices and exact decimal quantities for a bounded basket' do
      extra = product_hit.deep_dup
      extra['handle'] = 'battery'
      extra['variants'].first['price'] = '0.19'
      allow(sat_client).to receive(:get_product).with(handle: 'battery').and_return(extra)
      result = tool.perform(tool_context, query: '2 x handle:agras-t40, 3 × handle:battery')
      expect(result).to include('39998.57 EUR', 'before discounts, delivery and tax', 'Quantity on hand has not been verified')
      expect(tool_context.state[:verified_catalog_handles]).to eq(%w[agras-t40 battery])
    end

    it 'does not add partial card evidence when a basket is unavailable or has mixed currencies' do
      extra = product_hit.deep_dup
      extra['handle'] = 'battery'
      extra['variants'].first['currency'] = 'GBP'
      allow(sat_client).to receive(:get_product).with(handle: 'battery').and_return(extra, nil)
      2.times do
        result = tool.perform(tool_context, query: '2 x handle:agras-t40, 3 x handle:battery')
        expect(result).to include('Do not quote a total')
        expect(tool_context.state[:verified_catalog_handles]).to be_empty
      end
    end

    it 'rejects duplicate handles, malformed quantities and concealed pricing before any lookup' do
      expect(sat_client).not_to receive(:get_product)
      ['2 x handle:a, 3 x handle:A', '0 x handle:a, 3 x handle:b', '2 x handle:a, 3 x handle:b,'].each do |query|
        expect(tool.perform(tool_context, query: query)).to start_with('Ask')
      end
      assistant_config['reply_policy'] = { 'hide_prices' => true }
      expect(tool.perform(tool_context, query: '2 x handle:a, 3 x handle:b')).to include('unavailable')
    end

    it 'finds products through semantic knowledge search and fetches live product data' do
      allow(knowledge_search).to receive(:search).with('spraying drone', kinds: %w[catalog product]).and_return([passage])
      expect(sat_client).not_to receive(:search_products)

      result = tool.perform(tool_context, query: 'spraying drone')

      expect(result).to include('DJI Agras T40 Spraying Drone')
      expect(result).to include('19999.00 EUR')
      expect(result).to include('https://test-store.myshopify.com/products/agras-t40')
      expect(result).to include('Source index: 1')

      # Handles recorded in state
      expect(tool_context.state[:product_handles]).to include('agras-t40')
      expect(tool_context.state[Captain::Assistant::PRODUCT_HANDLES_STATE_KEY]).to include('agras-t40')
    end

    it 'shows the closest products for a need, labelled, and still refuses a neighbour for a named model' do
      allow(knowledge_search).to receive(:search).and_return([passage])

      result = tool.perform(tool_context, query: 'something for my vineyard, 8 hectares')
      expect(result).to start_with(described_class::CLOSEST_MATCHES).and include('DJI Agras T40 Spraying Drone', '19999.00 EUR')

      expect(tool.perform(tool_context, query: 'agras t50')).to eq('No verified matching product. Ask for the exact model or variant.')
    end

    it 'reuses cached products and does not perform get_product call' do
      tool_context.state[Captain::Assistant::PRODUCT_CACHE_STATE_KEY] = {
        'agras-t40' => product_hit
      }
      allow(knowledge_search).to receive(:search).and_return([passage])
      expect(sat_client).not_to receive(:get_product)

      result = tool.perform(tool_context, query: 'agras-t40')
      expect(result).to include('DJI Agras T40 Spraying Drone')
    end

    it 'returns no products found message when catalog KB yields no hits' do
      allow(knowledge_search).to receive(:search).and_return([])
      expect(sat_client).not_to receive(:get_product)

      result = tool.perform(tool_context, query: 'non-existent')
      expect(result).to eq('No products found matching: non-existent')
    end

    context 'when hide_stock is enabled in hook settings' do
      let(:hook_settings) do
        {
          'state' => 'connected',
          'encrypted_tool_key' => 'sat_tool_key_123',
          'hide_stock' => true
        }
      end

      before do
        allow(knowledge_search).to receive(:search).and_return([passage])
      end

      it 'removes availability and stock indicators from results' do
        result = tool.perform(tool_context, query: 'agras-t40')

        expect(result).not_to include('Available:')
        expect(result).not_to include('[Available: true]')
        expect(result).to include('DJI Agras T40 Spraying Drone')
      end
    end

    context 'when product is not found or fails to fetch' do
      it 'treats a failed lookup as unknown and withholds the card' do
        broken_passage = Captain::Knowledge::Search::Passage.new(
          kind: 'catalog',
          title: 'Broken Item',
          content: "Product handle: broken-item\nDefective item",
          score: 0.85,
          handle: 'broken-item',
          dataset_id: 'ds-catalog-1'
        )
        allow(knowledge_search).to receive(:search).and_return([broken_passage])
        allow(sat_client).to receive(:get_product).with(handle: 'broken-item').and_raise(StandardError, 'Network timeout')

        result = tool.perform(tool_context, query: 'broken-item')
        expect(result).to include('unknown')
        expect(tool_context.state[:product_handles]).to be_blank
      end
    end

    context 'when connection is disconnected' do
      before do
        allow(assistant).to receive(:shopify_catalog_tools_available?).and_return(false)
      end

      it 'returns error message' do
        result = tool.perform(tool_context, query: 'drone')
        expect(result).to include('Shopify is not connected for this account')
      end
    end
  end
end
# rubocop:enable RSpec/VerifiedDoubles
