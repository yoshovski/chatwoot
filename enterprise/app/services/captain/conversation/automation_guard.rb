# The lease protects the conversation. The completion key belongs to one incoming turn.
# Paid limits are independent of subscription billing and opt in per deployment.
class Captain::Conversation::AutomationGuard
  LEASE_SECONDS = 600
  WINDOW = 10.minutes
  CURRENT = :captain_automation_guard
  class LimitReached < StandardError; end

  def self.current = Thread.current[CURRENT]

  def self.interrupted?
    guard = current
    guard && (!guard.active? || guard.exhausted?)
  end

  def self.proactive(conversation, operation, &)
    guard = new(conversation)
    return if guard.limited?

    id = conversation.messages.where(private: false).maximum(:id)
    result = guard.run(id, operation: operation, &)
    result unless guard.exhausted? || %i[busy duplicate stale].include?(result)
  rescue LimitReached
    nil
  end

  # Whether this operation is done for the latest message, also when it decided to send nothing.
  def self.settled?(conversation, operation)
    new(conversation).done?(conversation.messages.where(private: false).maximum(:id), operation: operation)
  end

  # For a model call the turn can do without: at the spending limit only this call is skipped, and the turn goes on.
  def self.optional(&) = current ? current.optional(&) : yield

  def initialize(conversation)
    @conversation = conversation
    @scope = "captain:{#{conversation.account_id}}:inbox:#{conversation.inbox_id}:conversation:#{conversation.id}"
  end

  def run(message_id, operation: 'reply')
    key = done_key(message_id, operation)
    return :duplicate if Redis::Alfred.get(key)

    conflict = acquire("#{operation}:#{message_id}:")
    return conflict if conflict

    with_lease do
      next :duplicate if Redis::Alfred.get(key)

      result = yield
      next :stale unless active?

      Redis::Alfred.set(key, 'done', ex: 1.day.to_i) if completed?(operation, result)
      result
    end
  end

  def done?(message_id, operation: 'reply') = Redis::Alfred.get(done_key(message_id, operation)).present?
  def active? = Redis::Alfred.get(lock_key) == @lease
  def paused? = Redis::Alfred.get(pause_key).present?
  def pause! = Redis::Alfred.set(pause_key, 'paused', nx: true, ex: WINDOW.to_i)
  def exhausted? = @exhausted == true

  def optional
    @optional = true
    yield
  ensure
    @optional = false
  end

  def research!
    @research = true
  end

  def limited?
    paused? || answer_limit? || repeated?
  end

  # Called inside the retry middleware, once for each physical request (including tool continuations).
  def request
    raise LimitReached unless active?
    raise LimitReached if exhausted?
    return yield unless ENV['CAPTAIN_SPEND_LIMITS'] == 'on'

    budget = Captain::Conversation::SpendBudget.new(@conversation, research: @research == true)
    reserve!(budget)
    begin
      response = yield
      budget.settle(response.headers['x-litellm-response-cost'])
      response
    rescue RubyLLM::BadRequestError, RubyLLM::UnauthorizedError, Faraday::BadRequestError
      budget.release
      raise
    end
  end

  private

  def reserve!(budget)
    return if !paused? && budget.reserve

    @exhausted = true unless @optional
    raise LimitReached
  end

  def done_key(message_id, operation) = "#{@scope}:#{operation}:#{message_id}"

  def acquire(prefix)
    @lease = "#{prefix}#{SecureRandom.uuid}"
    return if Redis::Alfred.set(lock_key, @lease, nx: true, ex: LEASE_SECONDS)

    Redis::Alfred.get(lock_key).to_s.start_with?(prefix) ? :duplicate : :busy
  end

  def with_lease
    previous = self.class.current
    Thread.current[CURRENT] = self
    yield
  ensure
    Thread.current[CURRENT] = previous
    Redis::Alfred.delete_if_equals(lock_key, @lease)
  end

  def completed?(operation, result)
    result != :stale && (operation == 'reply' || result)
  end

  def lock_key = "#{@scope}:active"
  def pause_key = "#{@scope}:pause"

  def answer_limit?
    limit = ENV.fetch('CAPTAIN_MAX_ANSWERS_10M', '0').to_i
    return false unless limit.positive?

    messages = @conversation.messages.outgoing.without_widget_follow_ups
                            .where(sender_type: 'Captain::Assistant', private: false, created_at: WINDOW.ago..)
    messages.where("COALESCE(additional_attributes->>'captain_reply_final', 'true') = 'true'").limit(limit).count >= limit
  end

  def repeated?
    limit = ENV.fetch('CAPTAIN_REPEAT_LIMIT', '0').to_i
    return false if limit < 2

    recent = @conversation.messages.incoming.where(private: false, created_at: WINDOW.ago..).reorder(id: :desc).limit(limit)
    return false unless recent.size == limit && recent.none? { |m| m.attachments.exists? || m.content_type != 'text' }

    identical?(recent.pluck(:content))
  end

  def identical?(messages)
    texts = messages.map { |text| text.to_s.unicode_normalize(:nfkc).downcase.gsub(/[^[:alnum:]]+/, ' ').strip }
    texts.first.present? && texts.uniq.one?
  end
end
