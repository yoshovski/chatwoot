# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Concerns::Agentable do
  let(:dummy_class) do
    Class.new do
      include Concerns::Agentable

      attr_reader :account
      attr_accessor :temperature

      def initialize(name: 'Test Agent', temperature: 0.8, account: nil)
        @name = name
        @temperature = temperature
        @account = account
      end

      def self.name
        'DummyClass'
      end

      private

      def agent_name
        @name
      end

      def prompt_context
        { base_key: 'base_value' }
      end
    end
  end

  let(:account) { create(:account) }
  let(:dummy_instance) { dummy_class.new(account: account) }
  let(:mock_agents_agent) { instance_double(Agents::Agent) }

  before do
    account.disable_features!('captain_integration_v2')
    InstallationConfig.where(name: 'CAPTAIN_OPEN_AI_MODEL').destroy_all
    allow(Agents::Agent).to receive(:new).and_return(mock_agents_agent)
    allow(Captain::PromptRenderer).to receive(:render).and_return('rendered_template')
  end

  describe '#agent' do
    it 'creates an Agents::Agent with correct parameters' do
      expect(Agents::Agent).to receive(:new).with(
        name: 'Test Agent',
        instructions: instance_of(Proc),
        tools: [],
        model: Llm::Models.default_model_for('assistant'),
        headers: Llm::TenantTracking.headers(account_id: account.id, feature: 'assistant'),
        temperature: 0.8,
        response_schema: Captain::ResponseSchema
      )

      dummy_instance.agent
    end

    it 'uses default temperature when temperature is nil' do
      dummy_instance.temperature = nil

      expect(Agents::Agent).to receive(:new).with(
        hash_including(temperature: 0.5)
      )

      dummy_instance.agent
    end

    it 'converts temperature to float' do
      dummy_instance.temperature = '0.5'

      expect(Agents::Agent).to receive(:new).with(
        hash_including(temperature: 0.5)
      )

      dummy_instance.agent
    end
  end

  describe '#agent_instructions' do
    it 'calls Captain::PromptRenderer with base context' do
      expect(Captain::PromptRenderer).to receive(:render).with(
        'dummy_class',
        hash_including(base_key: 'base_value')
      )

      dummy_instance.agent_instructions
    end

    it 'merges context state when provided' do
      context_double = instance_double(Agents::RunContext,
                                       context: {
                                         state: {
                                           assistant_config: { 'feature_contact_attributes' => true },
                                           conversation: { id: 123 },
                                           contact: { name: 'John' }
                                         }
                                       })

      expected_context = {
        base_key: 'base_value',
        conversation: { id: 123 },
        contact: { name: 'John' },
        campaign: {}
      }

      expect(Captain::PromptRenderer).to receive(:render).with(
        'dummy_class',
        hash_including(expected_context)
      )

      dummy_instance.agent_instructions(context_double)
    end

    it 'merges campaign data from context state' do
      context_double = instance_double(Agents::RunContext,
                                       context: {
                                         state: {
                                           conversation: { id: 123 },
                                           contact: { name: 'John' },
                                           campaign: { id: 10, title: 'Summer Sale', message: 'Check it out' }
                                         }
                                       })

      expect(Captain::PromptRenderer).to receive(:render).with(
        'dummy_class',
        hash_including(
          campaign: { id: 10, title: 'Summer Sale', message: 'Check it out' }
        )
      )

      dummy_instance.agent_instructions(context_double)
    end

    it 'handles context without state' do
      context_double = instance_double(Agents::RunContext, context: {})

      expect(Captain::PromptRenderer).to receive(:render).with(
        'dummy_class',
        hash_including(
          base_key: 'base_value',
          conversation: {},
          contact: nil,
          campaign: {}
        )
      )

      dummy_instance.agent_instructions(context_double)
    end

    it 'can render a caller-specific prompt without changing the default prompt' do
      expect(Captain::PromptRenderer).to receive(:render).with(
        'copilot_reply_suggestion',
        hash_including(base_key: 'base_value')
      )

      dummy_instance.agent_instructions(nil, prompt_template: 'copilot_reply_suggestion')
    end
  end

  describe '#template_name' do
    it 'returns underscored class name' do
      expect(dummy_instance.send(:template_name)).to eq('dummy_class')
    end
  end

  describe '#agent_tools' do
    it 'returns empty array by default' do
      expect(dummy_instance.send(:agent_tools)).to eq([])
    end
  end

  describe '#agent_model' do
    it 'returns the assistant feature default model' do
      expect(dummy_instance.send(:agent_model)).to eq(Llm::Models.default_model_for('assistant'))
    end

    it 'returns account override model when present' do
      create(:installation_config, name: 'CAPTAIN_OPEN_AI_MODEL', value: 'gpt-4.1-nano')
      account.update!(captain_models: { 'assistant' => 'gpt-5.2' })

      expect(dummy_instance.send(:agent_model)).to eq('gpt-5.2')
    end

    it 'returns the installation model when account override is absent' do
      create(:installation_config, name: 'CAPTAIN_OPEN_AI_MODEL', value: 'gpt-4.1-nano')

      expect(dummy_instance.send(:agent_model)).to eq('gpt-4.1-nano')
    end

    it 'returns the Captain V2 default when Captain V2 is enabled' do
      create(:installation_config, name: 'CAPTAIN_OPEN_AI_MODEL', value: 'gpt-4.1-nano')
      account.enable_features!('captain_integration_v2')

      expect(dummy_instance.send(:agent_model)).to eq('gpt-6-luna')
      expect(account.reload.captain_models).to be_nil
    end

    it 'returns the assistant feature default model when account is nil' do
      agent = dummy_class.new(account: nil)

      expect(agent.send(:agent_model)).to eq(Llm::Models.default_model_for('assistant'))
    end
  end

  describe '#agent_response_schema' do
    it 'returns Captain::ResponseSchema' do
      expect(dummy_instance.send(:agent_response_schema)).to eq(Captain::ResponseSchema)
    end

    it 'returns schema with suggested_replies when requested' do
      schema = dummy_instance.send(:agent_response_schema, suggested_replies: true, max_suggested_replies: 4)
      expect(schema).not_to eq(Captain::ResponseSchema)
      schema_hash = schema.new.to_json_schema[:schema]
      expect(schema_hash.dig(:properties, :suggested_replies, :maxItems)).to eq(4)
      expect(schema_hash.dig(:properties, :suggested_replies, :items, :properties).keys).to eq(%i[label message])
      expect(schema_hash.dig(:properties, :suggested_replies, :items, :properties, :label, :maxLength)).to eq(50)
    end

    it 'returns schema with product_handles when product_cards requested' do
      schema = dummy_instance.send(:agent_response_schema, product_cards: true)
      expect(schema).not_to eq(Captain::ResponseSchema)
      schema_hash = schema.new.to_json_schema[:schema]
      expect(schema_hash.dig(:properties, :product_handles, :maxItems)).to eq(5)
      expect(schema_hash.dig(:properties, :product_handles, :items, :type)).to eq('string')
    end

    it 'returns schema with both suggested_replies and product_handles when both requested' do
      schema = dummy_instance.send(:agent_response_schema, suggested_replies: true, max_suggested_replies: 2, product_cards: true)
      schema_hash = schema.new.to_json_schema[:schema]
      expect(schema_hash.dig(:properties, :suggested_replies, :maxItems)).to eq(2)
      expect(schema_hash.dig(:properties, :product_handles, :maxItems)).to eq(5)
      expect(schema_hash[:required]).to include(:handoff_requested)
    end

    it 'requires a welcome only for the first AI reply with the AI greeting' do
      schema = Captain::ResponseSchema.for(welcome: true).new.to_json_schema[:schema]

      expect(schema[:required]).to include(:welcome)
      expect(Captain::ResponseSchema.for(welcome: false)).to eq(Captain::ResponseSchema)
    end

    it 'adds separate_parts only when an instruction asks for a separate message' do
      schema = Captain::ResponseSchema.for(separate_parts: true).new.to_json_schema[:schema]

      expect(schema.dig(:properties, :separate_parts, :items, :minimum)).to eq(1)
      expect(Captain::ResponseSchema.for).to eq(Captain::ResponseSchema)
    end

    it 'defines complete structured response parts with nested citation indexes' do
      schema = Captain::ResponseSchema.new.to_json_schema[:schema]
      response_parts = schema.dig(:properties, :response_parts)
      response_part = response_parts.dig(:items, :properties)

      expect(schema[:required]).to contain_exactly(:response_parts, :handoff_requested)
      expect(schema[:properties].keys).to eq(%i[response_parts handoff_requested])
      expect(response_parts).to include(type: 'array', minItems: 1)
      expect(response_part.dig(:text, :type)).to eq('string')
      expect(response_part.dig(:citation_indexes, :items, :type)).to eq('integer')
      expect(response_part.dig(:citation_indexes, :items, :minimum)).to eq(1)
      expect(schema[:properties]).not_to have_key(:response)
    end

    it 'requires the handoff decision with the answer' do
      schema = Captain::ResponseSchema.new.to_json_schema[:schema]

      expect(schema.dig(:properties, :handoff_requested, :type)).to eq('boolean')
    end
  end

  describe 'required methods' do
    let(:incomplete_class) do
      Class.new do
        include Concerns::Agentable
      end
    end

    let(:incomplete_instance) { incomplete_class.new }

    describe '#agent_name' do
      it 'raises NotImplementedError when not implemented' do
        expect { incomplete_instance.send(:agent_name) }
          .to raise_error(NotImplementedError, /must implement agent_name/)
      end
    end

    describe '#prompt_context' do
      it 'raises NotImplementedError when not implemented' do
        expect { incomplete_instance.send(:prompt_context) }
          .to raise_error(NotImplementedError, /must implement prompt_context/)
      end
    end
  end
end
