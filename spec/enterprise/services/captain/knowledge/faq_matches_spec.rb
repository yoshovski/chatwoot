require 'rails_helper'

RSpec.describe Captain::Knowledge::FaqMatches do
  let(:assistant) { create(:captain_assistant) }
  let(:search) { instance_double(Captain::Knowledge::Search) }

  it 'keeps ranked, eligible hits once and leaves the full approved relation unloaded' do
    first, second, excluded, weak = create_list(:captain_assistant_response, 4, assistant: assistant, account: assistant.account)
    scope = assistant.responses.approved.where.not(id: excluded.id)
    hits = [second, excluded, first, second, weak].map do |record|
      Captain::Knowledge::Search::Passage.new(kind: 'faq', record: record, score: record == weak ? 0.6 : 0.9)
    end
    allow(Captain::Knowledge::Search).to receive(:new).with(assistant, for_agents: true).and_return(search)
    allow(search).to receive(:search).with('warranty', kinds: ['faq']).and_return(hits)

    expect(described_class.new(assistant).candidates(scope, 'warranty')).to eq([second, first])
    expect(scope).not_to be_loaded
  end
end
