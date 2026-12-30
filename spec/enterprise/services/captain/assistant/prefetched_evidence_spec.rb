require 'rails_helper'

RSpec.describe Captain::Assistant::PrefetchedEvidence do
  let(:account) { create(:account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:context) { { state: {}, conversation_history: [] } }
  let(:catalog) { instance_double(Captain::Tools::CatalogProductSearchTool) }
  let(:faq) { instance_double(Captain::Tools::FaqLookupTool) }

  before do
    allow(assistant).to receive(:shopify_catalog_tools_available?).and_return(true)
    allow(Captain::Tools::CatalogProductSearchTool).to receive(:new).and_return(catalog)
    allow(Captain::Tools::FaqLookupTool).to receive(:new).and_return(faq)
    allow(catalog).to receive(:perform).with(anything, query: 'tent for two', limit: 5).and_return('Product: Ridge 2 tent')
    allow(faq).to receive(:search_ahead).with('tent setup time').and_return(Concurrent::Promises.fulfilled_future([:passage]))
    allow(faq).to receive(:present).with(anything, [:passage], ['tent setup time']).and_return('It takes 5 minutes for $189.')
  end

  def evidence(lookup)
    described_class.new(assistant).add_to(context, lookup)
    context[:state][:prefetched_evidence]
  end

  it 'gives the agent the results of both searches' do
    expect(evidence('catalog' => 'tent for two', 'knowledge' => 'tent setup time'))
      .to eq("Product search for \"tent for two\":\nProduct: Ridge 2 tent\n\nKnowledge search for \"tent setup time\":\nIt takes 5 minutes for $189.")
  end

  it 'follows the store policy for prices in knowledge results' do
    assistant.config['reply_policy'] = { 'hide_prices' => true }

    expect(evidence('knowledge' => 'tent setup time')).not_to include('$189')
  end

  it 'skips the product search without a connected store' do
    allow(assistant).to receive(:shopify_catalog_tools_available?).and_return(false)

    expect(evidence('catalog' => 'tent for two')).to be_nil
  end

  it 'lets the agent search itself when a search fails' do
    allow(faq).to receive(:search_ahead).and_return(Concurrent::Promises.rejected_future(StandardError.new('down')))
    expect(evidence('knowledge' => 'tent setup time')).to be_nil

    allow(catalog).to receive(:perform).and_raise(StandardError)
    expect(evidence('catalog' => 'tent for two')).to be_nil
  end

  it 'reaches the prompts of the main agent and a scenario' do
    context[:state][:prefetched_evidence] = 'Product: Ridge 2 tent'
    scenario = create(:captain_scenario, assistant: assistant, account: account)
    prompts = [assistant, scenario].map { |owner| owner.agent_instructions(Agents::RunContext.new(context)) }

    expect(prompts).to all(include('# Search Results For This Message', 'Product: Ridge 2 tent'))
  end
end
