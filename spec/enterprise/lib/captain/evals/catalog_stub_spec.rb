require 'rails_helper'

RSpec.describe Captain::Evals::CatalogStub do
  let(:assistant) { create(:captain_assistant) }
  let(:products) { Captain::Evals::ChatSuite.load('drone_shop').catalog }

  before do
    described_class.install!
    described_class.register(assistant, products)
  end

  after { described_class.release(assistant.id) }

  it 'gives the real product search an invented catalogue for this assistant only' do
    tool = Captain::Tools::CatalogProductSearchTool.new(assistant)
    found = tool.perform(Struct.new(:state).new({}), query: 'battery for the skiff 4')

    expect(found).to include('SB4 Battery for Skiff 4', '249.00')
    expect(assistant).to be_shopify_catalog_tools_available
    expect(create(:captain_assistant)).not_to be_shopify_catalog_tools_available
  end

  it 'answers like the product client' do
    client = described_class.client(assistant)

    expect(client.search_products(query: 'drone for mapping', limit: 2)['products'].size).to eq(2)
    expect(client.get_product(handle: 'KESTREL-120')).to include('title' => 'Kestrel 120', 'status' => 'active', 'price' => '112750.00')
    expect(client.get_inventory(handle: 'kestrel-120')).to eq('handle' => 'kestrel-120', 'available' => true)
    expect(client.get_product(handle: 'unknown')).to be_nil
  end

  it 'gives the real category tool the product types as collections' do
    tool = Captain::Tools::BrowseCatalogTool.new(assistant)

    expect(tool.perform(Struct.new(:state).new({}))).to include('Mapping drone', 'Battery')
  end

  it 'leaves assistants alone that are only a stand-in without an id' do
    described_class.release(assistant.id)

    expect(described_class.client(double)).to be_nil
  end
end
