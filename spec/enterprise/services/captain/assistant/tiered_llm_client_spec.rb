require 'rails_helper'

RSpec.describe Captain::Assistant::TieredLlmClient do
  describe '.chat' do
    let(:context) { instance_double(RubyLLM::Context) }
    let(:chat) { instance_double(RubyLLM::Chat) }

    before do
      allow(Llm::Config).to receive(:initialize!)
      allow(RubyLLM).to receive(:context).and_return(context)
      allow(context).to receive(:chat).and_return(chat)
      allow(chat).to receive(:with_headers).and_return(chat)
    end

    %w[gemini/gemini-3.5-flash-lite gemini/gemini-3.8-flash].each do |model|
      it "omits temperature for #{model}" do
        expect(chat).not_to receive(:with_temperature)
        expect(described_class.chat(model: model, timeout: 4.5, account_id: nil)).to eq(chat)
      end
    end

    it 'keeps the existing temperature for other deployments' do
      expect(chat).to receive(:with_temperature).with(0).and_return(chat)
      expect(described_class.chat(model: 'gpt-6-luna', timeout: 4.5, account_id: nil)).to eq(chat)
    end
  end
end
