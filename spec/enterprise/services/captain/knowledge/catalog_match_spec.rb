require 'rails_helper'

RSpec.describe Captain::Knowledge::CatalogMatch do
  let(:lamp) do
    { 'handle' => 'pine-p40', 'title' => 'Pine P40 lamp', 'available' => true,
      'variants' => [{ 'sku' => 'PN-40-R', 'title' => 'Red', 'price' => '43.20', 'currency' => 'EUR', 'available' => false },
                     { 'sku' => 'PN-40-B', 'title' => 'Blue', 'price' => '49', 'currency' => 'EUR', 'available' => true }] }
  end
  let(:store) do
    [lamp, { 'handle' => 'pine-p40-kit', 'title' => 'Pine P40 kit' }, { 'handle' => 'p40-battery', 'title' => 'P40 battery' },
     { 'handle' => 'pine-p400', 'title' => 'Pine P400 lamp' }]
  end

  it 'uses decimal arithmetic only for a unique price and currency' do
    selected = described_class.new('PN-40-R').select(store)
    expect(described_class.subtotal(selected, '3')).to include('129.6 EUR')
    expect(described_class.subtotal([lamp], '3')).to be_nil
    expect(described_class.subtotal(selected, '-2')).to be_nil
    selected.first['variants'].first.delete('currency')
    expect(described_class.subtotal(selected, '3')).to be_nil
  end

  it 'does not substitute a near match or choose arbitrarily between conflicting exact SKUs' do
    sku = described_class.new('PN-40-R')
    expect(sku.select(store, identifier: 'sku').first['handle']).to eq('pine-p40')
    expect(sku.select(store + [lamp.merge('handle' => 'different')], identifier: 'sku')).to be_empty
    expect(described_class.new('P40').select(store, identifier: 'handle')).to be_empty
    expect(described_class.new('P40').select(store, identifier: 'id')).to be_empty
  end

  it 'keeps live variant evidence together and does not change the cached product' do
    ['PN-40-R', 'P40 red lamp', 'red P40'].each do |query|
      result = described_class.new(query).select(store)
      expect(result.pluck('handle')).to eq(['pine-p40'])
      expect(result.first['variants']).to eq([lamp['variants'].first])
      expect(result.first['available']).to be(false)
    end
    expect(lamp['variants'].size).to eq(2)
  end

  it 'requires every substantive product term, including model suffixes and accessory qualifiers' do
    ['P40 socks', 'AA battery', 'phone case', 'P40S lamp', 'P40 blue red'].each do |query|
      expect(described_class.new(query).select(store)).to be_empty, query
    end
  end

  it 'keeps families, accessories and bundles separate and abstains on unseen products' do
    { 'P40' => ['pine-p40'], 'P40 kit' => ['pine-p40-kit'], 'P40 batteries' => ['p40-battery'],
      'P400' => ['pine-p400'], 'P41 lamp' => [], 'green P40' => [], 'socks' => [], 'lamp' => %w[pine-p40 pine-p400] }.each do |query, expected|
      expect(described_class.new(query).select(store).pluck('handle')).to eq(expected), query
    end
  end

  describe 'a need no title repeats' do
    let(:closest) { ->(query) { described_class.new(query).closest(store).pluck('handle') } }

    it 'keeps the search order and leaves parts out' do
      ['something for reading at night', 'light for a room of 20 m2', 'Leselicht für 8 Personen'].each do |need|
        expect(closest.call(need)).to eq(%w[pine-p40 pine-p40-kit pine-p400]), need
      end
    end

    it 'never offers a neighbour for a named model, article number or part' do
      ['P41 lamp', 'PN-41-R', '4006381333931', 'spare battery', 'the'].each { |query| expect(closest.call(query)).to be_empty, query }
    end

    it 'does not take another number of the same model for a match' do
      tents = [{ 'title' => 'Ridge 2 tent', 'handle' => 'ridge-2' }, { 'title' => 'Meadow 4 tent', 'handle' => 'meadow-4' }]

      expect(described_class.new('ridge 3').closest(tents).pluck('handle')).to eq(['meadow-4'])
      expect(described_class.new('something for 2 people').closest(tents).pluck('handle')).to eq(%w[ridge-2 meadow-4])
    end
  end
end
