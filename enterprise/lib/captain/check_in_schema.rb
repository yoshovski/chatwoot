class Captain::CheckInSchema < RubyLLM::Schema
  # For a follow-up the business scheduled itself: staying silent is no option.
  def self.scheduled
    output = new.to_json_schema.deep_dup
    schema = output.fetch(:schema)
    schema.fetch(:properties).delete(:stay_silent)
    schema[:required] = schema[:required].reject { |name| name.to_s == 'stay_silent' }
    output
  end

  boolean :stay_silent, description: 'True only when a business rule says not to write to this visitor now: nothing is then sent. Otherwise false.'
  string :text, description: 'One short check-in for the visitor, in their language'
  array :suggested_replies, description: 'Optional relevant next step buttons for the customer' do
    object do
      string :label, description: 'Button text: 2 to 4 words, e.g. "Shipping info" or "Warranty details"'
      string :message, description: 'What the customer sends when clicking: the full question or request'
    end
  end
end
