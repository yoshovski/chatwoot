require 'rails_helper'

RSpec.describe Captain::Assistant::TieredLlmClient do
  let(:assistant) { create(:captain_assistant) }
  let(:endpoint) { 'https://gateway.invalid/v1/chat/completions' }
  let(:router) { Captain::Assistant::IntentRouter.new(assistant: assistant) }
  let(:context) { { conversation_history: [], state: {} } }

  before do
    allow(Llm::Config).to receive(:initialize!)
    allow(RubyLLM).to receive(:context).and_wrap_original do |original, &configure|
      original.call do |config|
        configure.call(config)
        config.openai_api_base = 'https://gateway.invalid/v1'
        config.openai_api_key = SecureRandom.hex
      end
    end
  end

  %w[gemini/gemini-3.5-flash-lite gemini/gemini-3.8-flash gpt-6-luna].each do |model|
    it "serializes the exact supported request for #{model}" do
      response = { choices: [{ message: { role: 'assistant', content: '{"intent":"faq_kb","queries":["guide"]}' } }] }
      request = stub_request(:post, endpoint).with do |req|
        payload = JSON.parse(req.body)
        expect(payload).to include('model' => model, 'max_tokens' => 200, 'reasoning_effort' => 'minimal',
                                   'response_format' => { 'type' => 'json_object' })
        expect(req.headers['X-Litellm-Customer-Id']).to end_with("-account-#{assistant.account_id}")
        model.start_with?('gemini/') ? !payload.key?('temperature') : payload['temperature'] == 0
      end.to_return(status: 200, headers: { 'Content-Type' => 'application/json' }, body: response.to_json)
      with_modified_env CAPTAIN_INTENT_ROUTER_MODEL: model, CAPTAIN_INTENT_ROUTER_REASONING_EFFORT: 'minimal' do
        expect(router.classify(message: 'What is the setup procedure?', context: context)).to include('reason' => 'classified')
      end
      expect(request).to have_been_requested.once
    end
  end

  it 'reserves each physical request and settles the gateway charge before another call' do
    conversation = create(:conversation, account: assistant.account)
    guard = Captain::Conversation::AutomationGuard.new(conversation)
    budget = instance_double(Captain::Conversation::SpendBudget)
    allow(Captain::Conversation::SpendBudget).to receive(:new).with(conversation, research: true).and_return(budget)
    expect(budget).to receive(:reserve).twice.and_return(true, false)
    expect(budget).to receive(:settle).once.with('0.00025')
    body = { choices: [{ message: { role: 'assistant', content: '{"intent":"faq_kb","queries":["guide"]}' } }] }
    request = stub_request(:post, endpoint).to_return(status: 200, body: body.to_json,
                                                      headers: { 'Content-Type' => 'application/json', 'x-litellm-response-cost' => '0.00025' })
    with_modified_env CAPTAIN_SPEND_LIMITS: 'on' do
      guard.run(99) do
        guard.research!
        2.times { router.classify(message: 'How do I set it up?', context: context) }
        expect(guard).to be_exhausted
      end
    end
    expect(request).to have_been_requested.once
  end

  it 'identifies a rejected parameter without retrying the bad request' do
    request = stub_request(:post, endpoint).to_return(status: 400, headers: { 'Content-Type' => 'application/json' },
                                                      body: { error: { message: 'Unsupported temperature' } }.to_json)
    expect(router.classify(message: 'How do I set it up?', context: context)).to include('reason' => 'classifier_bad_request')
    expect(request).to have_been_requested.once
  end
end
