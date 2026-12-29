# frozen_string_literal: true

class Captain::Tools::TrackOrderTool < Captain::Tools::BasePublicTool
  include Captain::Tools::ShopifyToolHelpers

  description 'Track a customer order only when both the order number and the checkout email are known. ' \
              'Ask once for whatever is missing; then call it immediately.'
  param :order_number, type: 'string', desc: 'Customer-visible Shopify order number (e.g. #1001 or 1001)', required: true
  param :customer_email, type: 'string', desc: 'Customer email address used to verify ownership of the order', required: true

  def perform(tool_context, order_number:, customer_email:)
    tool_context.state.delete(Captain::Assistant::ORDER_STATE_KEY)
    client = shopify_sat_client
    unless client && @assistant.shopify_order_tracking_available?
      return failure_result('Shopify is not connected for this account', tool_context.state)
    end

    validation_error = validate_input(order_number, customer_email)
    return validation_error if validation_error

    number = order_number.to_s.strip
    email = customer_email.to_s.strip
    return UNVERIFIED unless identity(tool_context.state).matches?(number, email)

    lookup_and_format_order(client, number, email, tool_context.state)
  rescue ShopifyAgentTools::Client::Error => e
    Rails.logger.warn("SAT track_order failed error=#{e.class.name}")
    failure_result(UNVERIFIED, tool_context.state)
  end

  UNVERIFIED = 'Unable to verify those details. Please confirm the order number and checkout email. Do not disclose any order information.'

  def active?
    @assistant.shopify_order_tracking_available?
  end

  private

  def identity(state)
    Captain::Conversation::OrderIdentity.new(account_id: @assistant.account_id, conversation_id: state.dig(:conversation, :id),
                                             message_id: state[:responding_to_message_id])
  end

  def validate_input(order_number, customer_email)
    return 'Order number is required to track an order. Please ask the customer for their order number.' if order_number.to_s.strip.blank?

    if customer_email.to_s.strip.blank?
      return 'Customer email is required to verify ownership of the order. Please ask the customer for their email address.'
    end

    return UNVERIFIED unless order_number.to_s.strip.match?(Captain::Conversation::OrderIdentity::NUMBER)

    clean_email = customer_email.to_s.strip
    unless clean_email.match?(URI::MailTo::EMAIL_REGEXP)
      return 'The email address is invalid. Please confirm the email address associated with the order.'
    end

    nil
  end

  def lookup_and_format_order(client, clean_order_number, clean_email, state)
    result = client.track_order(order_number: clean_order_number, customer_email: clean_email)
    return UNVERIFIED unless result.is_a?(Hash) && result['found'] == true
    return UNVERIFIED unless result['verification'] == 'unique_order_v1'
    return UNVERIFIED unless Captain::Conversation::OrderIdentity.store_match?(clean_order_number, result['order_number'])
    return UNVERIFIED unless identity(state).matches?(clean_order_number, clean_email)

    # The reply shows this order as a card; the last order looked up in a run wins.
    state[Captain::Assistant::ORDER_STATE_KEY] = result.slice(*Captain::Assistant::ORDER_CARD_FIELDS)
    format_order(result)
  end

  def format_order(order)
    lines = ["Order: #{order['order_number']}"]
    lines << "Status: #{order_status(order)}"
    lines << "Payment: #{Captain::OrderStatus.payment(order['financial_status'])}" if order['financial_status'].present?
    lines << "Placed on: #{order['created_at']}" if order['created_at'].present?

    append_fulfillments!(lines, order['fulfillments'])
    append_order_items!(lines, order['items'])

    lines << "Order status page: #{order['status_page_url']}" if order['status_page_url'].present?
    lines.join("\n")
  end

  def append_fulfillments!(lines, fulfillments)
    return if fulfillments.blank?

    lines << "\nShipment tracking:"
    fulfillments.each { |f| lines << format_fulfillment(f) }
  end

  def order_status(order)
    return Captain::OrderStatus.cancelled if order['cancelled_at'].present?

    Captain::OrderStatus.fulfillment(order['fulfillment_status'])
  end

  def format_fulfillment(fulfillment)
    status_label = Captain::OrderStatus.shipment(fulfillment['display_status'] || fulfillment['status']) || 'In transit'
    shipment = "  - Shipment status: #{status_label}"
    shipment += " (Estimated delivery: #{fulfillment['estimated_delivery_at']})" if fulfillment['estimated_delivery_at'].present?

    tracking = format_tracking_info(fulfillment['tracking'])
    shipment += "\n    Tracking: #{tracking}" if tracking.present?

    items = Array(fulfillment['items']).map { |item| "#{item['name']} (x#{item['quantity']})" }
    shipment += "\n    Shipped items: #{items.join(', ')}" if items.present?
    shipment
  end

  def format_tracking_info(tracking_list)
    Array(tracking_list).filter_map do |t|
      info = [t['company'], t['number']].compact.join(' ')
      info += " (#{t['url']})" if t['url'].present?
      info.presence
    end.join(', ')
  end

  def append_order_items!(lines, items)
    return if items.blank?

    lines << "\nOrdered items:"
    items.each do |item|
      lines << "  - #{item['name']} (x#{item['quantity']})"
    end
  end
end
