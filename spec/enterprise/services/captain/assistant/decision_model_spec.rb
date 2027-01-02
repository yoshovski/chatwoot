require 'rails_helper'

RSpec.describe Captain::Assistant::DecisionModel do
  subject(:decide) { described_class.new(assistant).decide('visitor_meaning', questions, { visitor_message: 'dont email me' }) }

  let(:assistant) { create(:captain_assistant) }
  let(:questions) do
    { refusal: described_class::Question.new(ask: 'Refuses contact?', yes: 'A refusal', no: 'Anything else'),
      done: described_class::Question.new(ask: 'The end?', yes: 'A goodbye', no: 'Anything else') }
  end
  let(:chat) { instance_double(RubyLLM::Chat) }
  let(:router) { 'intent-router' }
  let(:asked) { [] }

  before { Redis::Alfred.delete(described_class::DOWN_KEY) }
  after { Redis::Alfred.delete(described_class::DOWN_KEY) }

  # The model of the router is the backup, so on its own it is the only model.
  def with_model(model = router, **env, &)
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

  it 'returns one answer of a chat model for each question' do
    chat_answers('{"refusal": true, "done": false}')

    with_model('small-model', CAPTAIN_INTENT_ROUTER_MODEL: 'small-model') { expect(decide).to eq(refusal: true, done: false) }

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

    expect(lines.grep(/Decision/)).to match([/stage=visitor_meaning model=intent-router no_answer error=Faraday::TimeoutError/])
    expect(lines.join).not_to include('dont email me')
  end

  it 'never costs the turn its answer at the spending limit' do
    conversation = create(:conversation)
    guard = Captain::Conversation::AutomationGuard.new(conversation)
    budget = instance_double(Captain::Conversation::SpendBudget, reserve: false)
    allow(Captain::Conversation::SpendBudget).to receive(:new).and_return(budget)
    allow(Captain::Assistant::TieredLlmClient).to receive(:chat) { guard.request { raise 'not reached' } }

    with_model(CAPTAIN_SPEND_LIMITS: 'on') do
      guard.run(1) do
        expect(decide).to be_nil
        expect(guard).not_to be_exhausted
        expect { guard.request { raise 'not reached' } }.to raise_error(Captain::Conversation::AutomationGuard::LimitReached)
        expect(guard).to be_exhausted
      end
    end
  end

  describe 'with Jev, which answers first' do
    let(:lines) { [] }

    before do
      create(:installation_config, name: 'CAPTAIN_OPEN_AI_API_KEY', value: 'test-key')
      create(:installation_config, name: 'CAPTAIN_OPEN_AI_ENDPOINT', value: 'https://llm.test/v1/')
      allow(Rails.logger).to receive(:warn) { |line| lines << line }
    end

    def jev_answers(status: 200, **answers)
      stub_request(:post, 'https://llm.test/v1/systemone')
        .to_return(status: status, headers: { 'Content-Type' => 'application/json' },
                   body: { answers: answers.transform_values { |probability| { noul: probability } }, usage: { input_tokens: 90 } }.to_json)
    end

    it 'takes a likely yes for a yes' do
      request = jev_answers(refusal: 0.93, done: 0.2)

      with_model(nil) { expect(decide).to eq(refusal: true, done: false) }

      expect(request.with(headers: { 'Authorization' => 'Bearer test-key' }) do |sent|
        body = JSON.parse(sent.body)
        body['model'] == described_class::DEFAULT && body['questions']['done'] == {
          'type' => 'noul', 'instructions' => 'The end?', 'criteria' => { 'true' => 'A goodbye', 'false' => 'Anything else' }
        }
      end).to have_been_requested
    end

    it 'leaves the question to the model of the router after an error, and asks that one alone for a minute' do
      request = jev_answers(status: 503)
      chat_answers('{"refusal": true, "done": false}')

      with_model(nil) do
        2.times do
          expect(described_class.new(assistant).decide('x', questions, { visitor_message: 'dont email me' })).to eq(refusal: true, done: false)
        end
      end

      expect(request).to have_been_requested.once
      expect(asked.size).to eq(2)
      expect(lines.grep(/Decision/)).to contain_exactly(/model=typesafe\S+ no_answer error=\S+Unusable/)
      expect(lines.join).not_to include('dont email me')
      expect(Redis::Alfred.ttl(described_class::DOWN_KEY)).to be_between(1, 60)
    end

    it 'stays without an answer when it is measured on its own' do
      jev_answers(status: 503)
      with_model(nil) { expect(described_class.new(assistant, backup: nil).decide('x', questions, {})).to be_nil }
      expect(Redis::Alfred.exists?(described_class::DOWN_KEY)).to be(false)
    end

    it 'also turns to the router after a timeout or half an answer' do
      chat_answers('{"refusal": true, "done": false}')
      jev_answers(refusal: 1)
      with_model(nil) { expect(decide).to eq(refusal: true, done: false) }

      Redis::Alfred.delete(described_class::DOWN_KEY)
      stub_request(:post, 'https://llm.test/v1/systemone').to_timeout
      with_model(nil) { expect(described_class.new(assistant).decide('x', questions, {})).to eq(refusal: true, done: false) }
    end

    it 'counts as a request of the conversation and gets a refused one back, like a chat model' do
      conversation = create(:conversation)
      budget = instance_double(Captain::Conversation::SpendBudget, reserve: true, settle: nil, release: nil)
      allow(Captain::Conversation::SpendBudget).to receive(:new).and_return(budget)
      chat_answers('{"refusal": true, "done": false}')

      with_model(nil, CAPTAIN_SPEND_LIMITS: 'on') do
        jev_answers(refusal: 1, done: 0)
        Captain::Conversation::AutomationGuard.new(conversation).run(1) { decide }
        expect(budget).to have_received(:settle).once

        [401, 403, 404, 429].each_with_index do |status, index|
          jev_answers(status: status)
          Redis::Alfred.delete(described_class::DOWN_KEY)
          Captain::Conversation::AutomationGuard.new(conversation).run(index + 2) { described_class.new(assistant).decide('x', questions, {}) }
        end
        expect(budget).to have_received(:release).exactly(4).times
      end
    end
  end
end
