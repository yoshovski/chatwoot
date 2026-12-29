class Api::V1::Widget::CampaignsController < Api::V1::Widget::BaseController
  skip_before_action :set_contact

  def index
    set_contact if request.headers['X-Auth-Token'].present?
    account = @web_widget.inbox.account
    @campaigns = if account.feature_enabled?('campaigns')
                   @web_widget
                     .inbox
                     .campaigns
                     .where(enabled: true, account_id: account.id)
                     .includes(:sender)
                 else
                   []
                 end
    @campaigns = @campaigns.select { |campaign| campaign.matches_contact_segment?(@contact) }
    @campaigns = @campaigns.select { |campaign| product_prompt_eligible?(campaign) }
  end

  private

  def product_prompt_eligible?(campaign)
    return true unless campaign.trigger_rules.to_h.key?('product_prompt')
    return false unless ChatwootApp.enterprise?

    Captain::ProductCampaign.new(@web_widget.inbox).eligible?(campaign)
  end
end
