# frozen_string_literal: true

require 'rails_helper'

# rubocop:disable RSpec/VerifiedDoubles
RSpec.describe Captain::Tools::TrackOrderTool do
  let(:account) do
    double(
      'Account',
      id: 1,
      name: 'Test Store',
      custom_attributes: {},
      hooks: hooks_relation,
      feature_enabled?: true
    )
  end
  let(:hooks_relation) { double('hooks_relation') }
  let(:assistant) do
    double(
      'Captain::Assistant',
      account: account,
      account_id: 1,
      config: {},
      shopify_order_tracking_available?: true
    )
  end
  let(:tool) { described_class.new(assistant) }
  let(:tool_context) { Struct.new(:state).new({}) }
  let(:hook) do
    double(
      'Integrations::Hook',
      app_id: 'shopify',
      shopify?: true,
      shopify_connected?: true,
      shopify_tool_key: 'sat_key',
      shopify_sat_client: sat_client,
      reference_id: 'test.myshopify.com',
      settings: { 'state' => 'connected' }
    )
  end
  let(:sat_client) { double('ShopifyAgentTools::Client') }

  before do
    allow(Shopify::FeatureGate).to receive(:workspace_enabled?).and_return(true)
    allow(hooks_relation).to receive(:find_by).with(app_id: 'shopify').and_return(hook)
    allow(tool).to receive(:log_tool_usage)
    allow(tool).to receive(:identity).and_return(instance_double(Captain::Conversation::OrderIdentity, matches?: true))
  end

  describe '#description and #parameters' do
    it 'has description and expected params' do
      expect(tool.description).to include('Track a customer order')
      expect(tool.parameters).to have_key(:order_number)
      expect(tool.parameters).to have_key(:customer_email)
    end
  end

  describe '#active?' do
    it 'returns true when shopify tools are available' do
      expect(tool.active?).to be true
    end

    it 'returns false when shopify tools are not available' do
      allow(assistant).to receive(:shopify_order_tracking_available?).and_return(false)
      expect(tool.active?).to be false
    end
  end

  describe '#perform' do
    it 'fails validation when order_number is blank' do
      result = tool.perform(tool_context, order_number: '', customer_email: 'customer@example.com')
      expect(result).to include('Order number is required')
    end

    it 'fails validation when customer_email is blank' do
      result = tool.perform(tool_context, order_number: '#1001', customer_email: '')
      expect(result).to include('Customer email is required')
    end

    it 'fails validation when customer_email is invalid' do
      result = tool.perform(tool_context, order_number: '#1001', customer_email: 'notanemail')
      expect(result).to include('email address')
      expect(result).to include('is invalid')
    end

    it 'returns message when order is not found or email does not match' do
      allow(sat_client).to receive(:track_order).with(
        order_number: '#1001',
        customer_email: 'customer@example.com'
      ).and_return({ 'found' => false })

      result = tool.perform(tool_context, order_number: '#1001', customer_email: 'customer@example.com')
      expect(result).to eq(described_class::UNVERIFIED)
      expect(result).not_to include('#1001', 'customer@example.com')
    end

    it 'rejects invented or malformed credentials before querying the store' do
      allow(tool).to receive(:identity).and_return(instance_double(Captain::Conversation::OrderIdentity, matches?: false))
      expect(sat_client).not_to receive(:track_order)
      %w[#1001 fake].each do |number|
        expect(tool.perform(tool_context, order_number: number, customer_email: 'other@example.org')).to eq(described_class::UNVERIFIED)
      end
    end

    it 'accepts a verified store prefix but suppresses status if the visitor changes during the lookup' do
      allow(sat_client).to receive(:track_order).and_return({ 'found' => true, 'verification' => 'unique_order_v1', 'order_number' => '#SHOP1001' })
      expect(tool.perform(tool_context, order_number: '1001', customer_email: 'guest@example.test')).to include('Order: #SHOP1001')
      before_lookup = instance_double(Captain::Conversation::OrderIdentity, matches?: true)
      after_lookup = instance_double(Captain::Conversation::OrderIdentity, matches?: false)
      allow(tool).to receive(:identity).and_return(before_lookup, after_lookup)
      expect(tool.perform(tool_context, order_number: '1001', customer_email: 'guest@example.test')).to eq(described_class::UNVERIFIED)
      expect(tool_context.state).not_to have_key(Captain::Assistant::ORDER_STATE_KEY)
    end

    it 'discards old and unknown verification receipts before formatting any detail' do
      [nil, false, 'unknown'].each do |receipt|
        tool_context.state[Captain::Assistant::ORDER_STATE_KEY] = { 'order_number' => 'prior' }
        allow(sat_client).to receive(:track_order).and_return(
          { 'found' => true, 'order_number' => '#1001', 'verification' => receipt, 'financial_status' => 'PAID' }.compact
        )
        expect(tool.perform(tool_context, order_number: '#1001', customer_email: 'customer@example.com')).to eq(described_class::UNVERIFIED)
        expect(tool_context.state).not_to have_key(Captain::Assistant::ORDER_STATE_KEY)
      end
    end

    it 'formats order details and tracking when order is found' do
      order_data = {
        'found' => true, 'verification' => 'unique_order_v1',
        'order_number' => '#1001',
        'fulfillment_status' => 'FULFILLED',
        'financial_status' => 'PAID',
        'created_at' => '2026-10-01T12:00:00Z',
        'status_page_url' => 'https://test.myshopify.com/orders/status/xyz',
        'items' => [
          { 'name' => 'DJI Battery', 'quantity' => 2 }
        ],
        'fulfillments' => [
          {
            'status' => 'SUCCESS',
            'display_status' => 'OUT_FOR_DELIVERY',
            'estimated_delivery_at' => '2026-10-07',
            'tracking' => [
              { 'company' => 'DHL Express', 'number' => 'DHL123456', 'url' => 'https://dhl.com/track/123' }
            ],
            'items' => [
              { 'name' => 'DJI Battery', 'quantity' => 2 }
            ]
          }
        ]
      }

      allow(sat_client).to receive(:track_order).with(
        order_number: '#1001',
        customer_email: 'customer@example.com'
      ).and_return(order_data)

      result = tool.perform(tool_context, order_number: '#1001', customer_email: 'customer@example.com')

      expect(result).to include(
        'Order: #1001',
        'Status: Shipped',
        'Payment: Paid',
        'Shipment status: Out for delivery',
        'Estimated delivery: 2026-10-07',
        'DHL Express DHL123456',
        'Shipped items: DJI Battery (x2)',
        'https://test.myshopify.com/orders/status/xyz'
      )
      expect(result).not_to include('PAID', 'OUT_FOR_DELIVERY')
      expect(tool_context.state[Captain::Assistant::ORDER_STATE_KEY]).to include(
        'order_number' => '#1001', 'financial_status' => 'PAID', 'fulfillments' => order_data['fulfillments']
      )
      expect(tool_context.state[Captain::Assistant::ORDER_STATE_KEY]).not_to have_key('found')
    end

    it 'reports a cancelled order as cancelled' do
      allow(sat_client).to receive(:track_order).and_return(
        'found' => true, 'verification' => 'unique_order_v1', 'order_number' => '#1002',
        'cancelled_at' => '2026-10-02T09:00:00Z', 'financial_status' => 'REFUNDED'
      )

      result = tool.perform(tool_context, order_number: '#1002', customer_email: 'customer@example.com')

      expect(result).to include('Status: Cancelled', 'Payment: Refunded')
    end

    it 'returns failure result when Shopify is disconnected' do
      allow(assistant).to receive(:shopify_order_tracking_available?).and_return(false)

      result = tool.perform(tool_context, order_number: '#1001', customer_email: 'customer@example.com')
      expect(result).to include('Shopify is not connected for this account')
    end
  end
end
# rubocop:enable RSpec/VerifiedDoubles
