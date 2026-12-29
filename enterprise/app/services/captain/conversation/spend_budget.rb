# Fixed UTC windows, integer microdollars. Unknown or timed-out calls retain the
# conservative charge until expiry. All keys share the tenant's Redis cluster slot.
class Captain::Conversation::SpendBudget
  RESERVE = <<~LUA.freeze
    for i, key in ipairs(KEYS) do
      if tonumber(redis.call('GET', key) or 0) + tonumber(ARGV[1]) > tonumber(ARGV[i+1]) then return 0 end
    end
    for _, key in ipairs(KEYS) do
      redis.call('INCRBY', key, ARGV[1])
      redis.call('EXPIRE', key, 90000)
    end
    return 1
  LUA
  ADJUST = <<~LUA.freeze
    for _, key in ipairs(KEYS) do
      if redis.call('EXISTS', key) == 1 then redis.call('INCRBY', key, ARGV[1]) end
    end
  LUA

  def initialize(conversation, research: false)
    tenant = "captain:{#{conversation.account_id}}"
    now = Time.current.to_i
    @limits = {
      "#{tenant}:day:#{now / 86_400}" => setting('TENANT_DAY'),
      "#{tenant}:visitor:#{conversation.contact_id}:#{now / 600}" => setting('VISITOR_10M'),
      "#{tenant}:conversation:#{conversation.id}:#{now / 600}" => setting('CONVERSATION_10M')
    }
    @limits["#{tenant}:research:#{now / 86_400}"] = setting('RESEARCH_DAY') if research
    @reservation = setting('REQUEST_RESERVE')
  end

  def reserve
    return false unless @reservation.positive? && @limits.values.all?(&:positive?)

    @reserved = Redis::Alfred.with { |redis| redis.eval(RESERVE, keys: @limits.keys, argv: [@reservation, *@limits.values]) == 1 }
  end

  def settle(usd)
    cost = BigDecimal(usd.to_s, exception: false)
    return unless cost&.finite? && cost.positive?

    adjust((cost * 1_000_000).ceil - @reservation)
  end

  def release = adjust(-@reservation)

  private

  def setting(name) = Integer(ENV.fetch("CAPTAIN_#{name}_MICRO_USD", '0'), exception: false) || 0

  def adjust(delta)
    return unless @reserved

    @reserved = false
    Redis::Alfred.with { |redis| redis.eval(ADJUST, keys: @limits.keys, argv: [delta]) }
  end
end
