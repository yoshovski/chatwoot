# The merchant pins one public product handle and language to a static campaign.
# The connected shop supplies the origin. No lookup or generation on page views.
class Captain::ProductCampaign
  def initialize(inbox)
    @inbox = inbox
  end

  def eligible?(campaign)
    return true unless campaign.trigger_rules.to_h.key?('product_prompt')

    assistant = @inbox.captain_assistant
    eligible_merchant?(assistant, campaign) && safe_copy?(assistant, campaign) && linked_product?(assistant, campaign.trigger_rules)
  end

  private

  def eligible_merchant?(assistant, campaign)
    return false unless assistant && assistant.account_id == campaign.account_id && campaign.inbox_id == @inbox.id

    assistant.account.feature_enabled?('captain_integration_v2') && assistant.config['widget_attention_enabled'] != false
  end

  def safe_copy?(assistant, campaign)
    policy = Captain::ReplyPolicy.new(assistant)
    return false unless policy.optional? && campaign.suggested_responses.blank? && campaign.message.to_s.length.between?(1, 119)

    !policy.unsafe?(campaign.message) && !campaign.message.match?(Captain::ReplyPolicy::LINK)
  end

  def linked_product?(assistant, rules)
    target = rules['product_prompt']
    return false unless valid_target?(target)

    url = Captain::Knowledge::CitationSources.new(assistant).product_url("product:#{target['handle']}")
    url.present? && url.start_with?('https://') && url == rules['url']
  end

  def valid_target?(target)
    return false unless target.is_a?(Hash) && target['locale'].is_a?(String) && I18n.locale_available?(target['locale'])

    target['handle'].is_a?(String) && target['handle'].match?(/\A[a-z0-9][a-z0-9_-]*\z/)
  end
end
