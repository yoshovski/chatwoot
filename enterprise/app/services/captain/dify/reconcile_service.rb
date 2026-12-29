# Re-uploads documents and FAQs whose Dify copy no longer exists, for example after a dataset was replaced.
# Without this they keep showing as synced while search can never find them.
class Captain::Dify::ReconcileService
  PAGE_SIZE = 100

  def initialize(assistant)
    @assistant = assistant
    @client = assistant.account.dify_knowledge_client
  end

  def perform
    @assistant.ensure_dify_datasets!
    config = @assistant.reload.config
    documents = missing(@assistant.documents.where("metadata->>'dify_document_id' IS NOT NULL"), config.fetch('dify_docs_dataset_id'))
    faqs = missing(@assistant.responses.where.not(dify_document_id: nil), config.fetch('dify_faq_dataset_id'))

    documents.each do |document|
      document.update!(dify_document_id: nil, dify_content_fingerprint: nil, dify_indexing_status: nil)
      Captain::Dify::SyncDocumentJob.perform_later(document.id)
    end
    # Clearing the ID makes the FAQ's commit callback enqueue its sync.
    faqs.each { |response| response.update!(dify_document_id: nil) }

    { documents: documents.size, faqs: faqs.size }
  end

  # Intentionally separate from perform. Never provision a dataset or enqueue a repair.
  def availability
    datasets = @assistant.config.values_at('dify_docs_dataset_id', 'dify_faq_dataset_id')
    raise ArgumentError, 'Two distinct configured Dify datasets required' unless datasets.all?(&:present?) && datasets.uniq.size == 2

    audit = Captain::Dify::AvailabilityAudit.new(@assistant)
    { documents: audit.documents(inventory(datasets.first)), faqs: audit.faqs(inventory(datasets.last)) }
  end

  private

  def missing(records, dataset_id)
    existing = dataset_document_ids(dataset_id)
    records.reject { |record| existing.include?(record.dify_document_id) }
  end

  def dataset_document_ids(dataset_id)
    each_document(dataset_id).to_set { |document| document.fetch('id') }
  end

  def inventory(dataset_id)
    each_document(dataset_id).with_object({}) do |document, inventory|
      id = document.fetch('id')
      raise ArgumentError, 'Invalid or duplicate Dify document ID' if id.blank? || inventory.key?(id)

      inventory[id] = document.slice('enabled', 'archived', 'indexing_status')
    end
  end

  def each_document(dataset_id, &block)
    return enum_for(__method__, dataset_id) unless block

    page = 1
    loop do
      result = @client.documents(dataset_id: dataset_id, keyword: '', page: page, limit: PAGE_SIZE)
      items = result.fetch('data')
      more = result.fetch('has_more')
      validate_page!(items, more)
      items.each(&block)
      break unless more

      page += 1
    end
  end

  def validate_page!(items, more)
    return if items.is_a?(Array) && [true, false].include?(more) && !(more && items.empty?)

    raise ArgumentError, 'Incomplete Dify listing'
  end
end
