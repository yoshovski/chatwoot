require 'rails_helper'

# The reply comes from a stubbed runner; the listener, the reply job, the form, the clicks and the follow-ups are the real code.
RSpec.describe Captain::Evals::SimulatedChat do
  let(:suite) { Captain::Evals::ChatSuite.load('drone_shop') }
  let(:runner) do
    instance_double(Captain::Assistant::AgentRunnerService, last_run_result: nil, handoff_completed?: false, response_discarded?: false)
  end
  let(:asked) { [] }
  let(:replies) { [] }

  before do
    allow(Captain::Assistant::AgentRunnerService).to receive(:new).and_return(runner)
    allow(runner).to receive(:generate_response) do |message_history:|
      asked << message_history.last[:content]
      replies.shift || answer('Happy to help.')
    end
  end

  def answer(text, **extra)
    { 'response' => text, 'response_parts' => [{ 'text' => text, 'citation_indexes' => [] }] }.merge(extra.stringify_keys)
  end

  def play(moves, **chat_case)
    described_class.new(suite: suite, test_case: { 'id' => 'T1', 'title' => 'Test', 'moves' => moves }.merge(chat_case.stringify_keys)).run
  end

  it 'plays a whole chat and writes nothing' do
    replies.push(answer('The AB-1560 lasts 1,500 cycles.'), answer('It costs $2,799.'))
    [Captain::Evals::KnowledgeStub, Captain::Evals::CatalogStub].each { |stub| allow(stub).to receive(:release).and_call_original }
    counts = -> { [Account, Captain::Assistant, Conversation, Message, Contact, WidgetAttentionSession, WidgetAttentionEvent].map(&:count) }
    chat = nil

    expect { chat = play([{ 'write' => 'How long does the AB-1560 last?' }, { 'write' => 'and the price?' }]) }.not_to(change(&counts))

    expect(asked).to eq(['How long does the AB-1560 last?', 'and the price?'])
    expect(chat[:screen]).to include("Customer: How long does the AB-1560 last?\nAssistant: The AB-1560 lasts 1,500 cycles.",
                                     "Customer: and the price?\nAssistant: It costs $2,799.")
    expect(chat[:facts].to_h).to include(handoff: false, unanswered: [], contact_forms: 0, contact_saved: false)
    expect(chat[:error]).to be_nil
    expect([Captain::Evals::KnowledgeStub, Captain::Evals::CatalogStub]).to all(have_received(:release).with(Integer))
  end

  it 'lets the widget follow up when the customer stays quiet after a full answer' do
    allow(Captain::Conversation::CheckInService).to receive(:new).and_wrap_original do |original, **options|
      original.call(**options).tap { |service| allow(service).to receive(:payload).and_return({ text: 'Anything else about the battery?' }) }
    end
    chat = play([{ 'write' => 'How long does the AB-1560 last?' }, { 'quiet' => true }])

    expect(chat[:screen]).to end_with("#{Captain::Evals::Screen::QUIET}\nAssistant: Anything else about the battery?")
    expect(chat[:facts].follow_ups).to eq(1)
  end

  it 'answers a request for a person, shows the contact form and saves what the customer fills in' do
    chat = play([{ 'write' => 'Let me talk to a human' }, { 'fill_form' => true }])

    expect(chat[:facts].to_h).to include(handoff: true, contact_forms: 1, contact_saved: true, unanswered: [])
    expect(chat[:screen]).to match(/\[Contact form: name, email[^\n]*\]\nCustomer \(sent the form\): name, email/)
  end

  it 'clicks a shown button like the widget and types one that is not there' do
    buttons = ['Heron 4', 'Skiff 4'].map { |name| { 'label' => name, 'message' => "The #{name}, please" } }
    replies.push(answer('Which drone do you mean?', suggested_replies: buttons))
    chat = play([{ 'write' => 'I need a battery' }, { 'click' => 'skiff 4' }, { 'click' => 'Kestrel' }])

    expect(chat[:screen]).to include('Customer (clicked): The Skiff 4, please', 'Customer: Kestrel')
    expect(asked).to eq(['I need a battery', 'The Skiff 4, please', 'Kestrel'])
  end

  it 'shows the form in the language of the browser and a product card with its link' do
    forms = %w[it bg].map { |language| play([{ 'write' => 'operatore' }], browser_language: language)[:screen] }
    expect(forms).to match([/recapiti[^\n]*\n\[Contact form/, /за контакт[^\n]*\n\[Contact form/])

    card = { 'title' => 'Skiff 4', 'description' => '1499.00 USD', 'actions' => [{ 'text' => 'View product', 'uri' => 'https://shop.test/products/skiff-4' }] }
    conversation = create(:conversation)
    create(:message, conversation: conversation, message_type: :outgoing, content: 'Here', content_type: 'cards',
                     content_attributes: { items: [card] })
    expect(Captain::Evals::Screen.new(conversation).text)
      .to eq("Assistant: Here\n[Product card: Skiff 4 | 1499.00 USD | View product: https://shop.test/products/skiff-4]")
  end

  it 'keeps the order of a silence and a later click' do
    replies.push(answer('Which drone do you mean?', suggested_replies: [{ 'label' => 'Skiff 4', 'message' => 'Skiff 4' }]))
    chat = play([{ 'write' => 'I need a battery' }, { 'quiet' => true }, { 'click' => 'Skiff 4' }])

    expect(chat[:screen].lines.map(&:chomp).last(3)).to eq([Captain::Evals::Screen::QUIET, 'Customer (clicked): Skiff 4',
                                                            'Assistant: Happy to help.'])
  end

  it 'finds products and foreign questions in the knowledge search like production' do
    found = {}
    allow(runner).to receive(:generate_response) do
      tool = Captain::Tools::FaqLookupTool.new(Captain::Assistant.last)
      found[:product] = tool.perform(Struct.new(:state).new({}), query: 'AB-1560 charging cycles')
      found[:foreign] = tool.perform_queries(Struct.new(:state).new({}), queries: ['spedizione Italia'])
      answer('Ecco.')
    end
    play([{ 'write' => 'Spedite in Italia?' }], language: 'Italian')

    expect(found[:product]).to include('Product handle: ab-1560', '1,500')
    expect(found[:foreign]).to include('https://shop.test/pages/shipping')
  end

  it 'does not take the automatic welcome for an answer' do
    allow(Captain::Conversation::ResponseBuilderJob).to receive(:perform_now) do |conversation, assistant, message_id|
      Captain::Reply::EarlyWelcome.post(assistant: assistant, conversation: conversation, text: 'Welcome to Fernbrook!',
                                        responding_to_message_id: message_id)
    end
    chat = play([{ 'write' => 'Which drone is the smallest?' }])

    expect(chat[:screen]).to end_with('Assistant: Welcome to Fernbrook!')
    expect(chat[:facts].unanswered).to eq(['Which drone is the smallest?'])
  end

  it 'counts a reply that became "please rephrase" in any language' do
    replies.push(answer('Könnten Sie Ihre Frage bitte anders formulieren?'))
    facts = play([{ 'write' => 'Krieg ich mein Geld zurück?' }], browser_language: 'de')[:facts]

    expect(facts.checks({}).reject { |check| check[:pass] }.pluck(:name)).to eq(['fallbacks'])
  end

  it 'reports a message without any answer' do
    allow(Captain::Conversation::ResponseBuilderJob).to receive(:perform_now)
    chat = play([{ 'write' => 'hello?' }])

    expect(chat[:facts].unanswered).to eq(['hello?'])
    expect(chat[:facts].checks({})).to include(a_hash_including(name: 'answers_all', pass: false, required: true))
  end

  it 'blocks the chat when the reply job fails, although the customer gets a polite message' do
    allow(runner).to receive(:generate_response).and_raise(ArgumentError, 'broken')

    expect(play([{ 'write' => 'hello?' }, { 'write' => 'still there?' }])[:error]).to eq('ArgumentError: broken')
  end

  it 'gives the AI customer the chat as the widget shows it, until the customer leaves' do
    seen = []
    customer = instance_double(Captain::Evals::Customer)
    allow(Captain::Evals::Customer).to receive(:new).and_return(customer)
    allow(customer).to receive(:next_move) do |screen|
      seen << screen
      Captain::Evals::Customer::Move.new(action: seen.size == 1 ? 'write' : 'leave', text: 'Which drone is the smallest?', button: '')
    end
    play([], customer: 'A beginner', goal: 'Find the smallest drone')

    expect(seen).to eq(['', "Customer: Which drone is the smallest?\nAssistant: Happy to help."])
  end
end
