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

  describe 'with Jev' do
    before do
      create(:installation_config, name: 'CAPTAIN_OPEN_AI_API_KEY', value: 'test-key')
      create(:installation_config, name: 'CAPTAIN_OPEN_AI_ENDPOINT', value: 'https://llm.test/v1/')
    end

    def jev_answers(status: 200, **answers)
      stub_request(:post, 'https://llm.test/v1/systemone')
        .to_return(status: status, headers: { 'Content-Type' => 'application/json' },
                   body: { answers: answers.transform_values { |probability| { noul: probability } } }.to_json)
    end

    it 'takes a likely yes for a yes' do
      request = jev_answers(refusal: 0.93, done: 0.2)

      with_model('typesafe/jev-1') { expect(decide).to eq(refusal: true, done: false) }

      expect(request.with(headers: { 'Authorization' => 'Bearer test-key' }) do |sent|
        body = JSON.parse(sent.body)
        body['model'] == 'typesafe/jev-1' && body['questions']['done'] == {
          'type' => 'noul', 'instructions' => 'The end?', 'criteria' => { 'true' => 'A goodbye', 'false' => 'Anything else' }
        }
      end).to have_been_requested
    end

    it 'gives no answer after an error and keeps the text out of the log' do
      lines = []
      allow(Rails.logger).to receive(:warn) { |line| lines << line }
      jev_answers(status: 500)
      with_model('typesafe/jev-1') { expect(decide).to be_nil }
      stub_request(:post, 'https://llm.test/v1/systemone').to_timeout
      with_model('typesafe/jev-1') { expect(described_class.new(assistant).decide('x', questions, { visitor_message: 'dont email me' })).to be_nil }

      expect(lines.grep(/Decision/)).to match([/fallback=word_lists error=\S+Unusable/, /error=\S*Timeout/])
      expect(lines.join).not_to include('dont email me')
    end

    it 'counts as a request of the conversation, like every other model call' do
      jev_answers(refusal: 1, done: 0)
      guard = instance_double(Captain::Conversation::AutomationGuard)
      allow(Captain::Conversation::AutomationGuard).to receive(:current).and_return(guard)
      allow(guard).to receive(:request).and_yield

      with_model('typesafe/jev-1') { decide }

      expect(guard).to have_received(:request).once
    end
  end
end
