# Plays one whole chat on the real code: every message of the customer runs the real reply job, a click and a form go through
# the real listener, and silence lets the widget's follow-up service decide. Like CaseRunner it writes nothing: all records
# live in one transaction that is rolled back. Time passes by moving the records back, so chats can run side by side.
class Captain::Evals::SimulatedChat < Captain::Evals::CaseRunner
  ERRORS_THREAD_KEY = :captain_eval_generation_errors
  MAX_MOVES = 14
  READING_SECONDS = 15
  # The widget asks at most every three minutes, so a quiet customer stays quiet for longer than that.
  QUIET_SECONDS = Widget::AttentionService::CUE_COOLDOWN.to_i + 1
  KINDS = Enterprise::Widget::AttentionService::INTENTS.invert.freeze
  CONTACT = { 'name' => 'Alex Morgan', 'email' => 'alex@example.test', 'phone_number' => '+15550100' }.freeze

  # A failed generation ends in a polite message, which would look like an answer. It has to block the chat instead.
  module ErrorCapture
    def generate_response(...)
      super.tap do |response|
        Thread.current[ERRORS_THREAD_KEY] << response['error_reason'].to_s if response['error'] && Thread.current[ERRORS_THREAD_KEY]
      end
    end
  end

  # The same for an error anywhere else in the reply job, which ends in a handoff.
  module JobErrorCapture
    private

    def handle_error(error)
      Thread.current[ERRORS_THREAD_KEY] << "#{error.class.name}: #{error.message}".truncate(200) if Thread.current[ERRORS_THREAD_KEY]
      super
    end
  end

  def self.install!
    super
    return if @chat_installed

    Captain::Evals::CatalogStub.install!
    Captain::Assistant::AgentRunnerService.prepend(ErrorCapture)
    Captain::Conversation::ResponseBuilderJob.prepend(JobErrorCapture)
    @chat_installed = true
  end

  # Routing and the reply schema are set once for the whole run (ChatRun), because chats share the environment.
  def run
    self.class.install!
    observation = nil
    ActiveRecord::Base.transaction(requires_new: true) do
      _, @conversation = build_records
      models = Captain::Evals::ModelPreflight.new(@assistant).perform
      observation = play.merge(models)
      raise ActiveRecord::Rollback
    ensure
      # Here and not after the rollback, which takes the id from the assistant.
      [Captain::Evals::KnowledgeStub, Captain::Evals::CatalogStub].each { |stub| stub.release(@assistant.id) } if @assistant
    end
    observation
  end

  private

  def build_assistant(account)
    @assistant = super
    Captain::Evals::CatalogStub.register(@assistant, @suite.catalog) if @suite.catalog.any?
    @assistant
  end

  def knowledge_options
    { products: @suite.catalog.map do |product|
      Captain::Evals::CatalogStub.complete(product)
    end, foreign: @case.fetch('language', 'English') != 'English' }
  end

  # A website visitor is anonymous until they leave their details.
  def contact_attributes = { name: @case.fetch('contact_name', 'quiet-river-42') }

  # The widget sends the language of the browser with every chat.
  def build_conversation(account, inbox)
    super.tap do |conversation|
      language = { 'browser_language' => @case.fetch('browser_language', 'en') }
      conversation.update!(additional_attributes: conversation.additional_attributes.merge(language))
    end
  end

  def play
    Thread.current[ERRORS_THREAD_KEY] = []
    Thread.current[CALLS_THREAD_KEY] = 0
    @screen = Captain::Evals::Screen.new(@conversation)
    @customer = Captain::Evals::Customer.new(@case) if @case['goal']
    @unanswered = []
    make_moves
    { screen: @screen.text, facts: Captain::Evals::ChatFacts.new(@conversation, @assistant, unanswered: @unanswered),
      llm_calls: Thread.current[CALLS_THREAD_KEY], error: Thread.current[ERRORS_THREAD_KEY].uniq.join(', ').presence }
  ensure
    Thread.current[CALLS_THREAD_KEY] = Thread.current[ERRORS_THREAD_KEY] = nil
  end

  # The fixed moves of the case, then the AI customer until it leaves. A failed generation ends the chat.
  def make_moves
    fixed = @case.fetch('moves', []).map { |move| fixed_move(move) }
    MAX_MOVES.times do
      move = fixed.shift || @customer&.next_move(@screen.text)
      break if move.nil? || move.action == 'leave'

      make(move)
      break if Thread.current[ERRORS_THREAD_KEY].any?
    end
  end

  def fixed_move(move)
    name, value = move.first
    Captain::Evals::Customer::Move.new(action: name == 'quiet' ? 'stay_quiet' : name, text: name == 'write' ? value : '',
                                       button: name == 'click' ? value : '')
  end

  def make(move)
    case move.action
    when 'write' then write(move.text)
    when 'click' then click(move.button)
    when 'fill_form' then fill_form
    when 'stay_quiet' then stay_quiet
    end
  end

  def write(text)
    pass_time(READING_SECONDS)
    message = @conversation.messages.create!(account: @conversation.account, inbox: @conversation.inbox, sender: @conversation.contact,
                                             message_type: :incoming, content: text)
    # Runs after the commit in production, and this transaction never commits.
    message.send(:reopen_conversation)
    tell_listener(:message_created, message)
    reply_to(message, text)
  end

  # A customer who names a button that is not there would have typed it.
  def click(label)
    message = @screen.buttons_message
    item = message&.content_attributes.to_h['items'].to_a.find { |option| option['title'].casecmp?(label) }
    return write(label) unless item

    pass_time(READING_SECONDS)
    message.reload.update!(content_attributes: message.content_attributes.merge('submitted_values' => [item.slice('title', 'value')]))
    @screen.note("Customer (clicked): #{message.selected_option_text}")
    tell_listener(:message_updated, message)
    reply_to(message, item['title'])
  end

  def fill_form
    return unless (form = @screen.open_form)

    pass_time(READING_SECONDS)
    values = form.content_attributes['items'].map { |item| { 'name' => item['name'], 'value' => CONTACT.fetch(item['name'], 'n/a') } }
    form.reload.update!(content_attributes: form.content_attributes.merge('submitted_values' => values))
    @screen.note("Customer (sent the form): #{values.pluck('name').join(', ')}")
    tell_listener(:message_updated, form)
  end

  # The widget waits for the time that was stamped on the reply and then asks the server, which may decide to say nothing.
  def stay_quiet
    reply = @screen.last_message
    @screen.note(Captain::Evals::Screen::QUIET)
    kind = KINDS[reply&.additional_attributes.to_h[Captain::Reply::Attention::INTENT_KEY]]
    if kind
      pass_time(Captain::Reply::Attention.seconds_before(kind, reply, @assistant) + 1)
      attention.perform(kind: kind, message_id: reply.id)
    end
    pass_time(QUIET_SECONDS)
  end

  def attention = Widget::AttentionService.new(contact_inbox: @conversation.contact_inbox, conversation: @conversation)

  def reply_to(message, text)
    attention.perform(kind: 'activity')
    Captain::Conversation::ResponseBuilderJob.perform_now(@conversation, @assistant, message.id)
    @conversation.reload
    @unanswered << text if @screen.replies_after(message.id).zero?
  end

  def tell_listener(event, message)
    CaptainListener.instance.public_send(event, Events::Base.new(event.to_s.tr('_', '.'), Time.zone.now, message: message))
    @conversation.reload
  end

  def pass_time(seconds)
    back = ->(column) { "#{column} = #{column} - interval '#{Integer(seconds)} seconds'" }
    # rubocop:disable Rails/SkipsModelValidations
    @conversation.messages.update_all([back.call('created_at'), back.call('updated_at')].join(', '))
    WidgetAttentionSession.where(contact_inbox_id: @conversation.contact_inbox_id).update_all(back.call('last_cue_at'))
    # rubocop:enable Rails/SkipsModelValidations
    @conversation.reload
  end
end
