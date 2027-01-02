require 'rails_helper'

RSpec.describe Captain::Conversation::VisitorMeaning do
  let(:conversation) { create(:conversation) }
  let(:assistant) { create(:captain_assistant, account: conversation.account) }
  let(:model) { instance_double(Captain::Assistant::DecisionModel) }
  let(:decision) { { person: false, refusal: true, done: false } }
  let(:asked) { [] }

  before do
    allow(Captain::Assistant::DecisionModel).to receive(:new).and_return(model)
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

    expect(decide(last)).to eq('person' => false, 'refusal' => true, 'done' => false)
    expect(asked).to eq([{ questions: %i[person refusal done], assistant_message: "Hello!\nMay we email you the offer?",
                           visitor_message: "no\ndont email me" }])
  end

  it 'keeps the decision on the message, so that a retry does not ask again' do
    message = say('dont email me').reload
    updated_at = message.updated_at
    2.times { expect(decide(message.reload)).to include('refusal' => true) }

    expect(asked.size).to eq(1)
    expect(message.reload.additional_attributes).to include('captain_meaning' => { 'person' => false, 'refusal' => true, 'done' => false })
    expect(message.updated_at).to eq(updated_at)
  end

  it 'takes a clicked button as the answer to our message' do
    buttons = reply('Which one?', content_type: :input_select, content_attributes: {
                      items: [{ title: 'A person', value: 'A person' }], submitted_values: [{ title: 'A person', value: 'A person' }]
                    })

    decide(buttons)
    expect(asked.first).to include(assistant_message: 'Which one?', visitor_message: 'A person')
    expect(buttons.reload.additional_attributes).not_to have_key('captain_meaning')
  end

  it 'asks about the rules of a business only when it has some' do
    assistant.update!(response_guidelines: ['Never message visitors who go quiet'])
    decide(say('how big is it?'))

    expect(asked.first).to include(questions: %i[person refusal done quiet_rule], business_rules: 'Never message visitors who go quiet')
  end

  it 'decides nothing without a text or an answer of the model' do
    expect(decide(say(nil, content_type: :text))).to be_nil
    allow(model).to receive(:decide).and_return(nil)
    message = say('hello')
    expect(decide(message)).to be_nil
    expect(message.reload.additional_attributes).not_to have_key('captain_meaning')
  end
end
