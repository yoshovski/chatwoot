require 'rails_helper'

# The direct answer, the main agent and a scenario must know the same things about the conversation.
RSpec.describe Captain::Assistant::PromptContext do
  let(:account) { create(:account) }
  let(:assistant) do
    create(:captain_assistant, account: account, name: 'Fern', description: 'Fernbrook sells tents.', product_name: 'Fernbrook',
                               config: { 'feature_contact_attributes' => true, 'tone' => 'friendly' })
  end
  let(:scenario) { create(:captain_scenario, assistant: assistant, account: account) }
  let(:state) do
    { assistant_config: assistant.config, timezone: 'Europe/Madrid', first_ai_reply: false,
      conversation: { id: 1, display_id: 41, status: 'pending', custom_attributes: { 'order' => 'A-1001' },
                      additional_attributes: { 'captain_reply_locale' => { 'locale' => 'en' } } },
      contact: { id: 7, name: 'Ann', email: 'ann@example.com', additional_attributes: { 'city' => 'Valencia', 'created_at_ip' => '203.0.113.9' } },
      campaign: { id: 3, title: 'Spring', message: 'Looking for a tent?' },
      turn: { in_progress: true, replying_to: 'Do you camp in summer?' } }
  end
  let(:context) { { state: state, conversation_history: [] } }
  let(:prompts) do
    run_context = Agents::RunContext.new(context)
    direct = Captain::Assistant::DirectResponseService.new(assistant: assistant, response_schema: nil).send(:prompt_context, context)
    [assistant.agent_instructions(run_context), scenario.agent_instructions(run_context), Captain::PromptRenderer.render('direct_response', direct)]
  end

  it 'gives every kind of reply the time, visitor, conversation, campaign and quoted message' do
    travel_to(Time.utc(2026, 12, 1, 11)) do
      expect(prompts).to all(include('Tuesday, December 01, 2026 12:00 PM CET', 'Ann', 'order: A-1001', 'Looking for a tent?',
                                     'Do you camp in summer?', 'Conversation Method'))
    end
  end

  it 'tells every kind of reply which language the customer writes, once the router named it' do
    expect(prompts).to all(include("- Reply in the language of the customer's last message.\n"))
    state[:customer_language] = 'English'
    expect([assistant, scenario].map { |agent| agent.agent_instructions(Agents::RunContext.new(context)) })
      .to all(include("the customer's last message, English, also in `welcome`."))
  end

  it 'gives every kind of reply the business and its tone' do
    expect(prompts).to all(include('Fernbrook sells tents.', assistant.tone_instruction))
  end

  it 'never shows IP addresses or internal attributes' do
    expect(prompts.join).not_to match(/203\.0\.113\.9|captain_reply_locale/)
  end

  it 'leaves the contact out when the business turned that off' do
    state[:assistant_config] = assistant.config.merge('feature_contact_attributes' => false)

    expect(prompts.join).not_to include('ann@example.com')
  end

  it 'keeps industry rules of single businesses out of every prompt' do
    expect(prompts.join).not_to match(/charger|batter(?:y|ies)|generator/i)
  end

  it 'stays short' do
    # About 3,500 tokens. A longer prompt costs time on every reply and hides the rules that matter.
    expect(prompts.map(&:length)).to all(be < 14_000)
  end
end
