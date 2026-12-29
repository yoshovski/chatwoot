module Captain::Assistant::DuplicateReply
  # Some completions contain two identical JSON objects. Only collapse exact copies
  # that pass this runner's schema. Never choose between replies or replay tools.
  def self.recover(raw, schema_class)
    return unless raw.is_a?(String)

    text = raw.strip
    return unless text.start_with?('{') && text.end_with?('}')

    middle = text.length / 2
    first = text[0...middle].rstrip
    return unless first == text[middle..].lstrip

    reply = JSON.parse(first)
    schema = schema_class.new.to_json_schema.fetch(:schema)
    reply if JSONSchemer.schema(schema.to_json).valid?(reply)
  rescue JSON::ParserError
    nil
  end
end
