require 'rails_helper'

RSpec.describe Captain::Assistant::DecisionModel do
  subject(:decide) { described_class.new(assistant).decide('visitor_meaning', questions, { visitor_message: 'dont email me' }) }

  let(:assistant) { create(:captain_assistant) }
  let(:questions) do
    { refusal: described_class::Question.new(ask: 'Refuses contact?', yes: 'A refusal', no: 'Anything else'),
      done: described_class::Question.new(ask: 'The end?', yes: 'A goodbye', no: 'Anything else') }
  end
  let(:chat) { instance_double(RubyLLM::Chat) }
  let(:asked) { [] }

  def with_model(model = nil, **env, &)
    with_modified_env({ CAPTAIN_INTENT_ROUTING_MODE: 'on', CAPTAIN_DECISION_MODEL: model }.merge(env), &)
  end

  def chat_answers(content)
    allow(Captain::Assistant::TieredLlmClient).to receive(:chat).and_return(chat)
    allow(chat).to receive_messages(with_params: chat, with_instructions: chat)
    allow(Captain::Assistant::TieredLlmClient).to receive(:generate) do |*, input|
      asked << JSON.parse(input)
      instance_double(RubyLLM::Message, content: content)
    end
  end

  it 'asks the model of the router by default and returns one answer for each question' do
    chat_answers('{"refusal": true, "done": false}')

    with_model(CAPTAIN_INTENT_ROUTER_MODEL: 'small-model') { expect(decide).to eq(refusal: true, done: false) }

    expect(Captain::Assistant::TieredLlmClient).to have_received(:chat).with(hash_including(model: 'small-model'))
    expect(asked.first).to include('data' => { 'visitor_message' => 'dont email me' })
    expect(asked.first['questions']['refusal']).to eq('question' => 'Refuses contact?', 'true' => 'A refusal', 'false' => 'Anything else')
  end

  it 'gives no answer rather than a partial or unclear one' do
    ['{"refusal": true}', '{"refusal": true, "done": "maybe"}', 'no json', '[]'].each do |content|
      chat_answers(content)
      with_model { expect(decide).to be_nil }
    end
  end

  it 'stays out of the way when it is off or the workspace has no routing' do
    chat_answers('{"refusal": true, "done": false}')

    with_model('off') { expect(decide).to be_nil }
    with_modified_env(CAPTAIN_INTENT_ROUTING_MODE: 'off') { expect(described_class.new(assistant).decide('x', questions, {})).to be_nil }
    expect(asked).to be_empty
  end

  it 'gives no answer after an error and keeps the text out of the log' do
    lines = []
    allow(Rails.logger).to receive(:warn) { |line| lines << line }
    allow(Captain::Assistant::TieredLlmClient).to receive(:chat).and_raise(Faraday::TimeoutError, 'dont email me')
    with_model { expect(decide).to be_nil }

    expect(lines.grep(/Decision/)).to match([/stage=visitor_meaning fallback=word_lists error=Faraday::TimeoutError/])
    expect(lines.join).not_to include('dont email me')
  end

  it 'never costs the turn its answer at the spending limit' do
    conversation = create(:conversation)
    guard = Captain::Conversation::AutomationGuard.new(conversation)
    budget = instance_double(Captain::Conversation::SpendBudget, reserve: false)
    allow(Captain::Conversation::SpendBudget).to receive(:new).and_return(budget)
    allow(Captain::Assistant::TieredLlmClient).to receive(:chat) { guard.request { raise 'not reached' } }

    with_model(nil, CAPTAIN_SPEND_LIMITS: 'on') do
      guard.run(1) do
        expect(decide).to be_nil
        expect(guard).not_to be_exhausted
        expect { guard.request { raise 'not reached' } }.to raise_error(Captain::Conversation::AutomationGuard::LimitReached)
        expect(guard).to be_exhausted
      end
    end
  end
end
