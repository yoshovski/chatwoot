require 'rails_helper'

RSpec.describe Captain::Llm::HelpCenterCurationService do
  let(:account) { create(:account) }
  let(:service) { described_class.new(account: account, links: ['https://example.com/help']) }

  before do
    allow(service).to receive(:api_key_configured?).and_return(true)
    allow(service).to receive(:execute_ruby_llm_request).and_return(message: {})
  end

  it 'curates with the onboarding default' do
    service.perform

    expect(service).to have_received(:execute_ruby_llm_request).with(hash_including(model: 'gpt-6-luna'))
  end

  it 'honors the account onboarding model' do
    account.update!(captain_models: { 'onboarding_content_generation' => 'gpt-5.1' })
    service.perform

    expect(service).to have_received(:execute_ruby_llm_request).with(hash_including(model: 'gpt-5.1'))
  end
end
