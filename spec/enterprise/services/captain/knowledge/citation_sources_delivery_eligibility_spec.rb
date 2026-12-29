require 'rails_helper'

RSpec.describe Captain::Knowledge::CitationSources do
  let(:assistant) { create(:captain_assistant) }
  let(:document) { create(:captain_document, assistant: assistant, account: assistant.account, status: :available) }
  let(:sources) { described_class.new(assistant) }

  it 'withdraws links after a record is disabled, hidden or stale' do
    reference = "doc:#{document.id}"
    expect(sources.source_document(reference)).to eq(document)
    document.update!(enabled: false)
    expect(sources.source_document(reference)).to be_nil
    document.update!(enabled: true, agents_only: true)
    expect(sources.source_document(reference)).to be_nil
    document.update!(agents_only: false, metadata: { 'dify_indexing_status' => 'error' })
    expect(sources.source_document(reference)).to be_nil
  end

  it 'does not expose foreign documents' do
    other = create(:captain_document, status: :available)
    expect(sources.source_document("doc:#{other.id}")).to be_nil
  end
end
