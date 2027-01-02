namespace :captain do
  desc 'Ask the decision model about invented messages in many languages - CAPTAIN_DECISION_MODEL=typesafe/jev-1.16.0'
  task decisions: :environment do
    run = Captain::Evals::DecisionRun.new.perform
    puts "Model: #{Captain::Assistant::DecisionModel.model}", run.summary, run.mistakes
  end
end
