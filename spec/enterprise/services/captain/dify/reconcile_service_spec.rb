require 'rails_helper'

RSpec.describe Captain::Dify::ReconcileService do
  include_context 'with Dify credential encryption'
  let(:account) do
    create(:account, dify_base_url: 'https://dify.example.test', dify_knowledge_api_key: 'private-key',
                     dify_embedding_model: 'example-embedding', dify_embedding_model_provider: 'example/provider')
  end
  let(:assistant) do
    create(:captain_assistant, account: account).tap do |assistant|
      assistant.update!(config: assistant.config.merge('dify_faq_dataset_id' => 'faq-ds', 'dify_docs_dataset_id' => 'docs-ds'))
    end
  end
  let(:client) { instance_double(Dify::KnowledgeClient) }
  let!(:kept_document) { create(:captain_document, assistant: assistant, account: account, metadata: { 'dify_document_id' => 'kept-doc' }) }
  let!(:lost_document) { create(:captain_document, assistant: assistant, account: account, metadata: { 'dify_document_id' => 'lost-doc' }) }
  let!(:kept_faq) { create(:captain_assistant_response, assistant: assistant, account: account, dify_document_id: 'kept-faq') }
  let!(:lost_faq) { create(:captain_assistant_response, assistant: assistant, account: account, dify_document_id: 'lost-faq') }

  before do
    allow(account).to receive(:dify_knowledge_client).and_return(client)
    allow(client).to receive(:documents).with(dataset_id: 'docs-ds', keyword: '', page: 1, limit: 100)
                                        .and_return('data' => [{ 'id' => 'kept-doc' }], 'has_more' => true)
    allow(client).to receive(:documents).with(dataset_id: 'docs-ds', keyword: '', page: 2, limit: 100)
                                        .and_return('data' => [{ 'id' => 'other-doc' }], 'has_more' => false)
    allow(client).to receive(:documents).with(dataset_id: 'faq-ds', keyword: '', page: 1, limit: 100)
                                        .and_return('data' => [{ 'id' => 'kept-faq' }], 'has_more' => false)
  end

  it 'clears and re-syncs only the records whose Dify document is gone' do
    result = nil

    expect { result = described_class.new(assistant).perform }
      .to have_enqueued_job(Captain::Dify::SyncDocumentJob).with(lost_document.id).exactly(:once)
      .and have_enqueued_job(Captain::Dify::SyncFaqJob).with(lost_faq.id).exactly(:once)

    expect(result).to eq(documents: 1, faqs: 1)
    expect(lost_document.reload.dify_document_id).to be_nil
    expect(lost_faq.reload.dify_document_id).to be_nil
    expect(kept_document.reload.dify_document_id).to eq('kept-doc')
    expect(kept_faq.reload.dify_document_id).to eq('kept-faq')
  end

  describe '#availability' do
    let(:audit) { described_class.new(assistant) }
    let(:ready) { { 'enabled' => true, 'archived' => false, 'indexing_status' => 'completed' } }

    before do
      [kept_document, lost_document].each do |doc|
        doc.update!(status: :available, sync_status: :synced, dify_indexing_status: 'completed')
      end
      allow(client).to receive(:documents).with(dataset_id: 'docs-ds', keyword: '', page: 1, limit: 100)
                                          .and_return('data' => [ready.merge('id' => 'kept-doc', 'enabled' => false)], 'has_more' => true)
      allow(client).to receive(:documents).with(dataset_id: 'faq-ds', keyword: '', page: 1, limit: 100)
                                          .and_return(
                                            'data' => [ready.merge('id' => 'kept-faq'), ready.merge('id' => 'lost-faq', 'enabled' => false)],
                                            'has_more' => false
                                          )
    end

    it 'counts disabled, missing, unmatched and unverified rows without writing or exposing identifiers' do
      expect(assistant).not_to receive(:ensure_dify_datasets!)
      expect(client).not_to receive(:update_documents_status)
      result = nil
      expect { result = audit.availability }.not_to have_enqueued_job
      expect(result[:documents]).to eq(rows: 2, eligible: 2, disabled_remote: 1, missing_remote: 1, unmatched_remote: 1)
      expect(result[:faqs]).to eq(rows: 2, eligible: 2, disabled_remote: 1, unverified_revision: 1, unmatched_remote: 0)
      expect(lost_document.reload.dify_document_id).to eq('lost-doc')
      expect(lost_faq.reload.dify_document_id).to eq('lost-faq')
    end

    it 'respects private and paused parent documents and distinguishes an unknown remote state' do
      kept_faq.update!(documentable_type: 'Captain::Document', documentable_id: kept_document.id)
      kept_document.update!(agents_only: true)
      expect(audit.availability[:faqs]).to include(eligible: 1, available_but_excluded: 1)
      kept_document.update!(agents_only: false, enabled: false)
      expect(audit.availability[:faqs]).to include(eligible: 1, available_but_excluded: 1)
      allow(client).to receive(:documents).with(dataset_id: 'faq-ds', keyword: '', page: 1, limit: 100)
                                          .and_return('data' => [{ 'id' => 'lost-faq' }], 'has_more' => false)
      expect(audit.availability[:faqs]).to include(unknown_status: 1)
    end

    it 'refuses duplicate identities and missing configuration with no repair fallback' do
      allow(client).to receive(:documents).with(dataset_id: 'docs-ds', keyword: '', page: 2, limit: 100)
                                          .and_return('data' => [{ 'id' => 'kept-doc' }], 'has_more' => false)
      expect { audit.availability }.to raise_error(ArgumentError, /duplicate/)
      assistant.config.delete('dify_docs_dataset_id')
      expect { audit.availability }.to raise_error(ArgumentError, /configured/)
    end
  end
end
