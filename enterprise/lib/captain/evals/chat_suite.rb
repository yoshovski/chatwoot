# A YAML file of invented customers who chat with the assistant of one invented business. See README.md for the format.
class Captain::Evals::ChatSuite < Captain::Evals::Suite
  DIRECTORY = Rails.root.join('enterprise/lib/captain/evals/chats')
  CASE_KEYS = %w[id title customer goal language moves success expect must_pass known_issue settings scenarios waiting locale browser_language
                 contact_name page].freeze
  MOVES = %w[write click quiet fill_form].freeze

  def self.names = DIRECTORY.glob('*.yml').map { |path| path.basename('.yml').to_s }.sort

  def self.load(name)
    path = DIRECTORY.join("#{name}.yml")
    raise Invalid, "Chat suite not found: #{name}" unless names.include?(name)

    new(name, YAML.safe_load_file(path))
  end

  def catalog = business.fetch('catalog', [])

  # Ids of other suites are no mistake here; ChatRun reports an id that no suite knows.
  def cases(only: nil) = only ? data.fetch('cases').select { |chat| only.include?(chat['id']) } : super()

  private

  def validate_case!(chat)
    id = chat['id']
    raise Invalid, 'every chat needs id and title' unless id.present? && chat['title'].present?

    known!(id, 'keys', chat.keys, CASE_KEYS)
    known!(id, 'expectation', chat.fetch('expect', {}).keys, Captain::Evals::ChatFacts::EXPECTATIONS)
    chat.fetch('moves', []).each { |move| validate_move!(id, move) }
    raise Invalid, "#{id}: needs a customer with a goal, or moves" unless playable?(chat)
    raise Invalid, "#{id}: needs success or expect" if chat['success'].blank? && chat['expect'].blank?

    id
  end

  # With a goal an AI customer takes over after the fixed moves; without one the chat ends there.
  def playable?(chat) = chat['moves'].present? || (chat['customer'].present? && chat['goal'].present?)

  def known!(id, what, given, allowed)
    unknown = given - allowed
    raise Invalid, "#{id}: unknown #{what} #{unknown.join(', ')}" if unknown.any?
  end

  def validate_move!(id, move)
    name = move.is_a?(Hash) && move.size == 1 ? move.keys.first : nil
    raise Invalid, "#{id}: unknown move #{move.inspect}" unless MOVES.include?(name)
  end
end
