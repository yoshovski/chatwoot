# The next move of an AI customer.
class Captain::Evals::CustomerSchema < RubyLLM::Schema
  string :reason, description: 'In a few words, what you think of the last answer'
  string :action, enum: Captain::Evals::Customer::ACTIONS
  string :text, description: 'Your message for write, otherwise empty'
  string :button, description: 'The exact button text for click, otherwise empty'
end
