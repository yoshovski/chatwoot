namespace :captain do
  desc 'Let AI customers chat with the assistant and grade the chats - SUITE=outdoor_shop ONLY=S01 REPEAT=2 PARALLEL=4 BASELINE=old.json CONFIRM=1'
  task chats: :environment do
    run = Captain::Evals::ChatRun.from_env
    run.check_setup!
    puts "#{run.chats} chats, #{run.parallel} at a time, about #{run.estimated_calls} LLM calls."
    if run.estimated_calls > 100 && ENV['CONFIRM'] != '1'
      puts 'More than 100 LLM calls: set CONFIRM=1 to run.'
      exit 2
    end

    run.perform { |chat| puts "#{chat[:id]} #{chat[:blocked] ? 'blocked' : { true => 'ok', false => 'failed' }[chat[:pass]]} #{chat[:title]}" }
    paths = Captain::Evals::ChatReport.new(run, out_dir: ENV.fetch('OUT', Rails.root.join('tmp/evals').to_s)).write
    puts "#{run.verdict}: #{paths.join(' ')}"
    exit(run.passed? ? 0 : 1)
  rescue Captain::Evals::Suite::Invalid, Captain::Evals::Run::SetupError => e
    puts "Setup error: #{e.message}"
    exit 2
  end
end
