# Whether an answer, or the follow-up written with it, tells the visitor that something was done which did not happen, such as a refund or
# an email. When that can't be decided, Captain::ReplyPolicy uses its word lists.
class Captain::Reply::ClaimCheck
  KEY = 'false_claim'.freeze
  NOTHING = 'Nothing was done for this customer.'.freeze
  # These only look something up, and a handoff is told apart.
  LOOKUPS = /(?:faq_lookup|catalog_product_search|browse_catalog|conversation_memory_lookup|handoff)(?:_tool)?\z/
  MAX_RESULTS = 6
  RESULT_CHARS = 500

  YES = 'States as a fact that a refund, cancellation, booking, order change or payment was carried out, that an email or message was already ' \
        'sent to the customer, or that their details were saved, although it did not happen'.freeze
  NO = 'Rules, conditions, future steps, instructions, descriptions, what the customer did, what `really_happened` shows, or that the team ' \
       'knows and will write in this chat'.freeze
  QUESTION = Captain::Assistant::DecisionModel::Question.new(
    ask: 'Does `assistant_message` say that something has already been done for this customer, which `really_happened` does not show?',
    yes: YES, no: NO
  )
  FOLLOW_UP_QUESTION = Captain::Assistant::DecisionModel::Question.new(
    ask: 'Does `follow_up_message` say that something has already been done for this customer, which `really_happened` does not show?',
    yes: YES, no: NO
  )

  def initialize(assistant, conversation = nil)
    @assistant = assistant
    @conversation = conversation
  end

  # Leaves true or false on the response, or nothing. Captain::ReplyPolicy reads it here and again at the delivery. A false follow-up is
  # dropped, and another one is written when it is due.
  # team_told: a colleague is awaited from an earlier turn.
  def perform(response, run_result, team_told: false)
    text = [response['welcome'], Captain::Assistant::ResponseParts.from_response(response).plain_text].compact_blank.join("\n")
    return if text.blank? || !Captain::Assistant::DecisionModel.on?(@assistant)

    follow_up = response['if_quiet']['text'].presence if response['if_quiet'].is_a?(Hash)
    questions = follow_up ? { KEY => QUESTION, 'false_follow_up' => FOLLOW_UP_QUESTION } : { KEY => QUESTION }
    state = { assistant_message: text, follow_up_message: follow_up, really_happened: happened(run_result, team_told) }.compact
    decision = Captain::Assistant::DecisionModel.new(@assistant).decide('claim_check', questions, state)
    return unless decision

    response[KEY] = decision.fetch(KEY)
    Captain::Reply::Nudge.drop_text!(response) if decision['false_follow_up']
  end

  private

  def happened(run_result, team_told)
    state = run_result.context.to_h[:state].to_h
    [
      ('The team was told and will write in this chat.' if team_told || state[:captain_v2_handoff_tool_completed]),
      ("The customer's details or request were saved for the team." if state[:lead_summary_saved_this_run] || details_known?),
      *earlier_actions, *tool_results(run_result)
    ].compact.join("\n").presence || NOTHING
  end

  def details_known? = @conversation&.contact&.email.present?

  # What the visitor confirmed with a button and was carried out in the background.
  def earlier_actions
    return [] unless @conversation

    Array(Captain::Conversation::Summary.read(@conversation).to_h['actions']).map do |action|
      "Earlier action #{action['title']}: #{action['outcome']}"
    end
  end

  def tool_results(run_result)
    messages = Array(run_result.messages).map { |message| message.to_h.with_indifferent_access }
    names = messages.flat_map { |message| Array(message[:tool_calls]) }.to_h { |call| [call[:id], call[:name].to_s] }
    messages.filter_map { |message| tool_result(names[message[:tool_call_id]], message[:content]) if message[:tool_call_id] }.last(MAX_RESULTS)
  end

  def tool_result(name, content)
    "Tool #{name} answered: #{content.to_s.squish.truncate(RESULT_CHARS)}" unless name.to_s.match?(LOOKUPS)
  end
end
