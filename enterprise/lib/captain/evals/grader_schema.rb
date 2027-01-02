# One answer for every question about a finished chat.
class Captain::Evals::GraderSchema < RubyLLM::Schema
  array :answers do
    object do
      string :id, description: 'The id of the question'
      string :reason, description: 'One short sentence'
      string :quote, description: 'The words of the assistant that decide it, or empty'
      boolean :yes, description: 'true when the statement holds for this chat'
    end
  end
end
