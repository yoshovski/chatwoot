# Metadata-only public eligibility. Remote availability cannot establish revision parity.
class Captain::Dify::AvailabilityAudit
  BOOLEANS = [true, false].freeze

  def initialize(assistant)
    @assistant = assistant
    @documents = assistant.documents.for_account(assistant.account_id)
  end

  def documents(inventory)
    keys = @documents.pluck(:id, Arel.sql("metadata->>'dify_document_id'"))
    compare(keys, eligible_documents.ids.to_set, inventory)
  end

  def faqs(inventory)
    responses = @assistant.responses.by_account(@assistant.account_id)
    public_faqs = responses.approved.enabled_for_search.visible_to_customers
    eligible = public_faqs.where("documentable_type IS DISTINCT FROM 'Captain::Document'")
                          .or(public_faqs.where(documentable_id: eligible_documents.select(:id)))
    compare(responses.pluck(:id, :dify_document_id), eligible.ids.to_set, inventory)
  end

  private

  def eligible_documents
    @documents.available.enabled.where(agents_only: false, sync_status: [nil, :synced])
              .where("COALESCE(metadata->>'dify_indexing_status', 'completed') = 'completed'")
  end

  def compare(keys, eligible, inventory)
    counts = Hash.new(0)
    seen = Set.new
    keys.each do |id, key|
      raise ArgumentError, 'Duplicate Rails document binding' if key.present? && !seen.add?(key)

      counts[classify(key, eligible.include?(id), inventory[key])] += 1
    end
    counts.merge(rows: keys.size, eligible: eligible.size, unmatched_remote: (inventory.keys - seen.to_a).size)
  end

  def classify(key, eligible, remote)
    return absent_status(key, eligible) unless remote
    return :unknown_status unless known_status?(remote)
    return public_status(remote) if eligible

    unavailable?(remote) ? :excluded : :available_but_excluded
  end

  def absent_status(key, eligible)
    return eligible ? :missing_binding : :unkeyed_excluded if key.blank?

    eligible ? :missing_remote : :excluded
  end

  def public_status(remote)
    return :disabled_remote unless remote['enabled']

    unavailable?(remote) ? :unavailable_remote : :unverified_revision
  end

  def known_status?(remote)
    %w[enabled archived].all? { |field| BOOLEANS.include?(remote[field]) } && remote['indexing_status'].present?
  end

  def unavailable?(remote)
    !remote['enabled'] || remote['archived'] || remote['indexing_status'] != 'completed'
  end
end
