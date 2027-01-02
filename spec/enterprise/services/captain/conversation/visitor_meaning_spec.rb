require 'rails_helper'

RSpec.describe Captain::Conversation::VisitorMeaning do
  let(:conversation) { create(:conversation) }
  let(:assistant) { create(:captain_assistant, account: conversation.account) }
  let(:model) { instance_double(Captain::Assistant::DecisionModel) }
  let(:decision) { { person: false, refusal: true, done: false } }
  let(:asked) { [] }

  before do
    allow(Captain::Assistant::DecisionModel).to receive_messages(new: model, on?: true)
    allow(model).to receive(:decide) { |_stage, questions, state| (asked << { questions: questions.keys, **state }) && decision }
  end

  def say(text, **) = create(:message, conversation: conversation, message_type: :incoming, sender: conversation.contact, content: text, **)
  def reply(text, **) = create(:message, conversation: conversation, message_type: :outgoing, sender: assistant, content: text, **)
  def decide(message) = described_class.new(assistant: assistant, conversation: conversation, message: message).decide

  it 'reads all messages the visitor sent since our last reply, next to that reply' do
    say('hi')
    reply('Hello!')
    reply('May we email you the offer?')
    say('no')
    last = say('dont email me')

    expect(decide(last)).to eq('person' => false, 'refusal' => true, 'done' => false, 'quiet_rule' => false)
    expect(asked).to eq([{ questions: %i[person refusal done advice_failed], assistant_message: "Hello!\nMay we email you the offer?",
                           visitor_message: "no\ndont email me" }])
  end

  it 'keeps the decision on the message, so that a retry does not ask again' do
    message = say('dont email me').reload
    updated_at = message.updated_at
    2.times { expect(decide(message.reload)).to include('refusal' => true) }

    expect(asked.size).to eq(1)
    expect(message.reload.additional_attributes).to include('captain_meaning' => hash_including('refusal' => true))
    expect(message.updated_at).to eq(updated_at)
  end

  it 'does not read an old message into a new question' do
    say('Hello? I still want to talk to a human', created_at: 3.weeks.ago)
    decide(say('What are your opening hours?'))

    expect(asked.first).to include(visitor_message: 'What are your opening hours?')
  end

  it 'leaves a text that is too long to the word lists instead of deciding about a part of it' do
    expect(decide(say("Please do not email me. #{'details ' * 1100}"))).to be_nil
    reply('Of course.')
    decide(say("Please do not email me. #{'details ' * 300}"))
    expect(asked.sole[:visitor_message]).to start_with('Please do not email me.')
  end

  it 'takes a clicked button as the answer to our message and keeps the decision for that choice' do
    click = ->(title) { { items: [{ title: title, value: title }], submitted_values: [{ title: title, value: title }] } }
    buttons = reply('Sollen wir Sie anrufen?', content_type: :input_select, content_attributes: click.call('Lieber hier im Chat'))

    2.times { decide(buttons.reload) }
    expect(asked).to contain_exactly(hash_including(assistant_message: 'Sollen wir Sie anrufen?', visitor_message: 'Lieber hier im Chat'))
    expect(Captain::Leads::ContactPermission.new(conversation)).to be_declined

    buttons.update!(content_attributes: click.call('Ja, gern'))
    expect(Captain::Leads::ContactPermission.new(conversation)).not_to be_declined
  end

  it 'asks about the rules of a business only when it has some' do
    assistant.update!(response_guidelines: ['Never message visitors who go quiet'])
    decide(say('how big is it?'))

    expect(asked.first).to include(questions: %i[person refusal done advice_failed quiet_rule], business_rules: 'Never message visitors who go quiet')

    assistant.update!(response_guidelines: Array.new(50) { |index| "Rule #{index}: #{'be kind ' * 24}" })
    expect(decide(say('and how heavy?'))).not_to have_key('quiet_rule')
    expect(asked.last[:questions]).to eq(%i[person refusal done advice_failed])
  end

  it 'decides nothing without a text or an answer of the model' do
    expect(decide(say(nil, content_type: :text))).to be_nil
    allow(model).to receive(:decide).and_return(nil)
    message = say('hello')
    expect(decide(message)).to be_nil
    expect(message.reload.additional_attributes).not_to have_key('captain_meaning')
  end
end
