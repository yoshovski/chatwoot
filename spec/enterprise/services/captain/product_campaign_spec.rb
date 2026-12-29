require 'rails_helper'

RSpec.describe Captain::ProductCampaign do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:rules) do
    { 'url' => 'https://store.example.test/products/pine', 'product_prompt' => { 'locale' => 'de', 'handle' => 'pine' } }
  end
  let(:campaign) do
    build(:campaign, inbox: inbox, account: account, message: 'Hast du Fragen zur Lampe?', trigger_rules: rules, suggested_responses: [])
  end
  let(:policy) { described_class.new(inbox) }

  before do
    account.enable_features!('captain_integration_v2')
    create(:captain_inbox, inbox: inbox, captain_assistant: assistant)
    sources = instance_double(Captain::Knowledge::CitationSources)
    allow(Captain::Knowledge::CitationSources).to receive(:new).with(assistant).and_return(sources)
    allow(sources).to receive(:product_url).with('product:pine').and_return('https://store.example.test/products/pine')
  end

  it 'accepts only preset copy pinned to the connected merchant’s exact product URL' do
    expect(Captain::Assistant::TieredLlmClient).not_to receive(:generate)
    expect(policy.eligible?(campaign)).to be(true)
    campaign.trigger_rules['url'] = 'https://foreign.test/products/pine'
    expect(policy.eligible?(campaign)).to be(false)
    campaign.trigger_rules['product_prompt']['handle'] = '../other'
    expect(policy.eligible?(campaign)).to be(false)
  end

  it 'honors merchant opt-out before offering any page prompts' do
    assistant.update!(config: { 'follow_up_questions' => false })
    expect(policy.eligible?(campaign)).to be(false)
  end
end
