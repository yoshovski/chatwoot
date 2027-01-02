# Whether an answer tells the visitor that something was done which did not happen, such as a refund or an email. When that can't be
# decided, Captain::ReplyPolicy uses its word lists.
class Captain::Reply::ClaimCheck
  KEY = 'false_claim'.freeze
  NOTHING = 'Nothing was done for this customer.'.freeze
  QUESTION = Captain::Assistant::DecisionModel::Question.new(
    ask: 'Does `assistant_message` say that something has already been done for this customer, which `really_happened` does not show?',
    yes: 'States as a fact that a refund, cancellation, booking, order change or payment was carried out, that an email or message was already ' \
         'sent to the customer, or that their details were saved, although it did not happen',
    no: 'Rules, conditions, future steps, instructions, descriptions, what the customer did, what `really_happened` shows, or that the team ' \
        'knows and will write in this chat'
  )

  def initialize(assistant)
    @assistant = assistant
  end

  # Leaves true or false on the response, or nothing. Captain::ReplyPolicy reads it here and again at the delivery.
  # context: of the run that wrote the response. team_told: a colleague is awaited from an earlier turn.
  def perform(response, context, team_told: false)
    text = text_of(response)
    return if text.blank?

    state = { assistant_message: text, really_happened: happened(context, team_told) }
    decision = Captain::Assistant::DecisionModel.new(@assistant).decide('claim_check', { KEY => QUESTION }, state)
    response.merge!(decision) if decision
  end

  private

  def text_of(response)
    [response['welcome'], Captain::Assistant::ResponseParts.from_response(response).plain_text].compact_blank.join("\n")
  end

  def happened(context, team_told)
    state = context[:state].to_h
    [
      ('The team was told and will write in this chat.' if team_told || context[:captain_v2_handoff_tool_completed]),
      ("The customer's details or request were saved for the team." if state[:lead_summary_saved_this_run]),
      ('The order was looked up: its status in the message comes from the shop.' if state[Captain::Assistant::ORDER_STATE_KEY])
    ].compact.join("\n").presence || NOTHING
  end
end
