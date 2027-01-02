require 'rails_helper'

RSpec.describe Captain::Evals::ChatSuite do
  def suite(chat)
    data = { 'version' => 1, 'business' => { 'name' => 'Shop', 'description' => 'A shop', 'knowledge' => [] }, 'defaults' => {},
             'cases' => [{ 'id' => 'X1', 'title' => 'Chat' }.merge(chat)] }
    described_class.new('test', data)
  end

  it 'loads every chat suite with unique ids and enough chats that block a release' do
    chats = described_class.names.flat_map { |name| described_class.load(name).cases }

    expect(described_class.names).to include('drone_shop', 'streaming_software')
    expect(chats.pluck('id').uniq.size).to eq(chats.size)
    expect(chats.count { |chat| chat['must_pass'] }).to be >= 10
    expect(chats.filter_map { |chat| chat['language'] }.uniq.size).to be >= 5
  end

  it 'selects the chats of one suite when ids of several suites are given' do
    expect(described_class.load('drone_shop').cases(only: %w[D01 A01]).pluck('id')).to eq(['D01'])
    expect(described_class.load('streaming_software').cases(only: %w[D01])).to eq([])
  end

  it 'names what is wrong with a chat' do
    written = { 'moves' => [{ 'write' => 'hi' }] }

    expect { suite(written.merge('success' => ['Answers'])) }.not_to raise_error
    expect { suite(written) }.to raise_error(described_class::Invalid, /X1: needs success or expect/)
    expect { suite('customer' => 'A shopper', 'success' => ['Answers']) }.to raise_error(described_class::Invalid, /X1: needs a customer with a goal/)
    expect { suite('moves' => [{ 'shout' => 'hi' }], 'success' => ['Answers']) }.to raise_error(described_class::Invalid, /unknown move/)
    expect { suite(written.merge('expect' => { 'mood' => 'good' })) }.to raise_error(described_class::Invalid, /unknown expectation mood/)
    expect { suite(written.merge('sucess' => ['Answers'])) }.to raise_error(described_class::Invalid, /unknown keys sucess/)
  end
end
