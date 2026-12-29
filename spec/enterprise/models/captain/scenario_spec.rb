require 'rails_helper'

RSpec.describe Captain::Scenario, type: :model do
  describe 'associations' do
    it { is_expected.to belong_to(:assistant).class_name('Captain::Assistant') }
    it { is_expected.to belong_to(:account) }
  end

  describe 'validations' do
    it { is_expected.to validate_presence_of(:title) }
    it { is_expected.to validate_presence_of(:description) }
    it { is_expected.to validate_presence_of(:instruction) }
    it { is_expected.to validate_presence_of(:assistant_id) }
    it { is_expected.to validate_presence_of(:account_id) }
  end

  describe 'localized customer wording' do
    let(:scenario) do
      build(:captain_scenario, localized_reply_copy: { 'it' => 'Posso aiutarti con il tuo ordine?', 'es' => '¿Necesitas ayuda con tu pedido?' })
    end

    it 'includes only the selected language alongside the canonical scenario instructions' do
      context = Agents::RunContext.new({ state: { Captain::Conversation::CustomerLocale::STATE_KEY => 'it' } })
      prompt = scenario.agent_instructions(context)

      expect(prompt).to include(scenario.instruction, 'Posso aiutarti con il tuo ordine?')
      expect(prompt).not_to include('¿Necesitas ayuda con tu pedido?')
    end

    it 'keeps the original trigger available after transfer to the scenario' do
      scenario.description = 'Use for every trial question.'
      expect(scenario.agent_instructions).to include(scenario.description)
    end

    it 'respects business transfers without reopening a pending handoff' do
      rule = 'Transfer all school licensing requests'
      scenario.assistant.handoff_rules = [rule]

      expect(scenario.agent_instructions).to include(rule)
      expect(scenario.agent_instructions(Agents::RunContext.new({ state: { handoff_tool_disabled: true } }))).not_to include(rule)
    end

    it 'rejects an unsupported locale or a non-text entry' do
      scenario.localized_reply_copy = { 'xx' => 'Hello' }
      expect(scenario).not_to be_valid
      scenario.localized_reply_copy = { 'it' => ['Ciao'] }
      expect(scenario).not_to be_valid
    end
  end

  describe 'scopes' do
    let(:account) { create(:account) }
    let(:assistant) { create(:captain_assistant, account: account) }

    describe '.enabled' do
      it 'returns only enabled scenarios' do
        enabled_scenario = create(:captain_scenario, assistant: assistant, account: account, enabled: true)
        disabled_scenario = create(:captain_scenario, assistant: assistant, account: account, enabled: false)

        expect(described_class.enabled.pluck(:id)).to include(enabled_scenario.id)
        expect(described_class.enabled.pluck(:id)).not_to include(disabled_scenario.id)
      end
    end
  end

  describe 'callbacks' do
    let(:account) { create(:account) }
    let(:assistant) { create(:captain_assistant, account: account) }

    describe 'before_save :resolve_tool_references' do
      it 'calls resolve_tool_references before saving' do
        scenario = build(:captain_scenario, assistant: assistant, account: account)
        expect(scenario).to receive(:resolve_tool_references)
        scenario.save
      end
    end
  end

  describe '#handoff_key' do
    let(:account) { create(:account) }
    let(:assistant) { create(:captain_assistant, account: account) }

    it 'uses id plus readable slug for persisted scenarios' do
      scenario = create(:captain_scenario, assistant: assistant, account: account,
                                           title: 'Handle complex refund requests requiring manager approval steps')

      expect(scenario.handoff_key).to start_with("scenario_#{scenario.id}_")
      expect(scenario.handoff_key).to end_with('_agent')
      expect("handoff_to_#{scenario.handoff_key}".length).to be <= 60
    end

    it 'uses a truncated slug key for unsaved scenarios' do
      scenario = build(:captain_scenario, assistant: assistant, account: account,
                                          title: 'Troubleshoot payment gateway errors for recurring subscription charges')

      expect(scenario.handoff_key).to match(/\Ascenario_draft_[a-z0-9_]+_agent\z/)
      expect("handoff_to_#{scenario.handoff_key}".length).to be <= 60
    end

    it 'stays within length budget even for large ids' do
      scenario = build(:captain_scenario, assistant: assistant, account: account,
                                          title: 'A very long scenario title used only for budget verification')
      allow(scenario).to receive(:id).and_return(1_234_567_890_123_456_789)

      expect("handoff_to_#{scenario.handoff_key}".length).to be <= 60
    end

    it 'exposes handoff keys in assistant prompt context' do
      scenario = create(:captain_scenario, assistant: assistant, account: account)

      prompt_context = assistant.send(:prompt_context)
      scenario_config = prompt_context[:scenarios].find { |entry| entry[:title] == scenario.title }

      expect(scenario_config[:key]).to eq(scenario.handoff_key)
    end
  end

  describe 'tool validation and population' do
    let(:account) { create(:account) }
    let(:assistant) { create(:captain_assistant, account: account) }

    before do
      # Mock available tools
      allow(described_class).to receive(:built_in_tool_ids).and_return(%w[
                                                                         add_contact_note add_private_note update_priority
                                                                       ])
    end

    describe 'validate_instruction_tools' do
      it 'is valid with valid tool references' do
        scenario = build(:captain_scenario,
                         assistant: assistant,
                         account: account,
                         instruction: 'Use [@Add Contact Note](tool://add_contact_note) to document')

        expect(scenario).to be_valid
      end

      it 'is invalid with invalid tool references' do
        scenario = build(:captain_scenario,
                         assistant: assistant,
                         account: account,
                         instruction: 'Use [@Invalid Tool](tool://invalid_tool) to process')

        expect(scenario).not_to be_valid
        expect(scenario.errors[:instruction]).to include('contains invalid tools: invalid_tool')
      end

      it 'is invalid with multiple invalid tools' do
        scenario = build(:captain_scenario,
                         assistant: assistant,
                         account: account,
                         instruction: 'Use [@Invalid Tool](tool://invalid_tool) and [@Another Invalid](tool://another_invalid)')

        expect(scenario).not_to be_valid
        expect(scenario.errors[:instruction]).to include('contains invalid tools: invalid_tool, another_invalid')
      end

      it 'is valid with no tool references' do
        scenario = build(:captain_scenario,
                         assistant: assistant,
                         account: account,
                         instruction: 'Just respond politely to the customer')

        expect(scenario).to be_valid
      end

      it 'is valid with blank instruction' do
        scenario = build(:captain_scenario,
                         assistant: assistant,
                         account: account,
                         instruction: '')

        # Will be invalid due to presence validation, not tool validation
        expect(scenario).not_to be_valid
        expect(scenario.errors[:instruction]).not_to include(/contains invalid tools/)
      end

      it 'is valid with custom tool references' do
        create(:captain_custom_tool, account: account, slug: 'custom_fetch-order')
        scenario = build(:captain_scenario,
                         assistant: assistant,
                         account: account,
                         instruction: 'Use [@Fetch Order](tool://custom_fetch-order) to get order details')

        expect(scenario).to be_valid
      end

      it 'is invalid with custom tool from different account' do
        other_account = create(:account)
        create(:captain_custom_tool, account: other_account, slug: 'custom_fetch-order')
        scenario = build(:captain_scenario,
                         assistant: assistant,
                         account: account,
                         instruction: 'Use [@Fetch Order](tool://custom_fetch-order) to get order details')

        expect(scenario).not_to be_valid
        expect(scenario.errors[:instruction]).to include('contains invalid tools: custom_fetch-order')
      end

      it 'is valid with disabled custom tool' do
        create(:captain_custom_tool, account: account, slug: 'custom_fetch-order', enabled: false)
        scenario = build(:captain_scenario,
                         assistant: assistant,
                         account: account,
                         instruction: 'Use [@Fetch Order](tool://custom_fetch-order) to get order details')

        expect(scenario).to be_valid
      end

      it 'is valid with mixed static and custom tool references' do
        create(:captain_custom_tool, account: account, slug: 'custom_fetch-order')
        scenario = build(:captain_scenario,
                         assistant: assistant,
                         account: account,
                         instruction: 'Use [@Add Note](tool://add_contact_note) and [@Fetch Order](tool://custom_fetch-order)')

        expect(scenario).to be_valid
      end
    end

    describe 'resolve_tool_references' do
      it 'populates tools array with referenced tool IDs' do
        scenario = create(:captain_scenario,
                          assistant: assistant,
                          account: account,
                          instruction: 'First [@Add Contact Note](tool://add_contact_note) then [@Update Priority](tool://update_priority)')

        expect(scenario.tools).to eq(%w[add_contact_note update_priority])
      end

      it 'sets tools to nil when no tools are referenced' do
        scenario = create(:captain_scenario,
                          assistant: assistant,
                          account: account,
                          instruction: 'Just respond politely to the customer')

        expect(scenario.tools).to be_nil
      end

      it 'handles duplicate tool references' do
        scenario = create(:captain_scenario,
                          assistant: assistant,
                          account: account,
                          instruction: 'Use [@Add Contact Note](tool://add_contact_note) and [@Add Contact Note](tool://add_contact_note) again')

        expect(scenario.tools).to eq(['add_contact_note'])
      end

      it 'updates tools when instruction changes' do
        scenario = create(:captain_scenario,
                          assistant: assistant,
                          account: account,
                          instruction: 'Use [@Add Contact Note](tool://add_contact_note)')

        expect(scenario.tools).to eq(['add_contact_note'])

        scenario.update!(instruction: 'Use [@Update Priority](tool://update_priority) instead')
        expect(scenario.tools).to eq(['update_priority'])
      end
    end
  end

  describe 'custom tool integration' do
    let(:account) { create(:account) }
    let(:assistant) { create(:captain_assistant, account: account) }

    before do
      allow(described_class).to receive(:built_in_tool_ids).and_return(%w[add_contact_note])
      allow(described_class).to receive(:built_in_agent_tools).and_return([
                                                                            { id: 'add_contact_note', title: 'Add Contact Note',
                                                                              description: 'Add a note' }
                                                                          ])
    end

    describe '#resolved_tools' do
      it 'includes custom tool metadata' do
        create(:captain_custom_tool, account: account, slug: 'custom_fetch-order',
                                     title: 'Fetch Order', description: 'Gets order details')
        scenario = create(:captain_scenario,
                          assistant: assistant,
                          account: account,
                          instruction: 'Use [@Fetch Order](tool://custom_fetch-order)')

        resolved = scenario.send(:resolved_tools)
        expect(resolved.length).to eq(1)
        expect(resolved.first[:id]).to eq('custom_fetch-order')
        expect(resolved.first[:title]).to eq('Fetch Order')
        expect(resolved.first[:description]).to eq('Gets order details')
      end

      it 'includes both static and custom tools' do
        create(:captain_custom_tool, account: account, slug: 'custom_fetch-order')
        scenario = create(:captain_scenario,
                          assistant: assistant,
                          account: account,
                          instruction: 'Use [@Add Note](tool://add_contact_note) and [@Fetch Order](tool://custom_fetch-order)')

        resolved = scenario.send(:resolved_tools)
        expect(resolved.length).to eq(2)
        expect(resolved.map { |t| t[:id] }).to contain_exactly('add_contact_note', 'custom_fetch-order')
      end

      it 'excludes disabled custom tools' do
        custom_tool = create(:captain_custom_tool, account: account, slug: 'custom_fetch-order', enabled: true)
        scenario = create(:captain_scenario,
                          assistant: assistant,
                          account: account,
                          instruction: 'Use [@Fetch Order](tool://custom_fetch-order)')

        custom_tool.update!(enabled: false)

        resolved = scenario.send(:resolved_tools)
        expect(resolved).to be_empty
      end
    end

    describe '#resolve_tool_instance' do
      it 'returns HttpTool instance for custom tools' do
        create(:captain_custom_tool, account: account, slug: 'custom_fetch-order')
        scenario = create(:captain_scenario, assistant: assistant, account: account)

        tool_metadata = { id: 'custom_fetch-order', custom: true }
        tool_instance = scenario.send(:resolve_tool_instance, tool_metadata)
        expect(tool_instance).to be_a(Captain::Tools::HttpTool)
      end

      it 'returns nil for disabled custom tools' do
        create(:captain_custom_tool, account: account, slug: 'custom_fetch-order', enabled: false)
        scenario = create(:captain_scenario, assistant: assistant, account: account)

        tool_metadata = { id: 'custom_fetch-order', custom: true }
        tool_instance = scenario.send(:resolve_tool_instance, tool_metadata)
        expect(tool_instance).to be_nil
      end

      it 'returns static tool instance for non-custom tools' do
        scenario = create(:captain_scenario, assistant: assistant, account: account)
        allow(described_class).to receive(:resolve_tool_class).with('add_contact_note').and_return(
          Class.new do
            def initialize(_assistant); end
          end
        )

        tool_metadata = { id: 'add_contact_note' }
        tool_instance = scenario.send(:resolve_tool_instance, tool_metadata)
        expect(tool_instance).not_to be_nil
        expect(tool_instance).not_to be_a(Captain::Tools::HttpTool)
      end
    end

    describe '#agent_tools' do
      it 'inherits the assistant tools without naming them' do
        scenario = create(:captain_scenario, assistant: assistant, account: account, instruction: 'Answer warranty questions')

        tool_names = scenario.send(:agent_tools).map(&:name)
        expect(tool_names).to contain_exactly('captain--tools--faq_lookup', 'captain--tools--handoff')
      end

      it 'adds the tools the instruction names once' do
        create(:captain_custom_tool, account: account, slug: 'custom_fetch-order')
        scenario = create(:captain_scenario,
                          assistant: assistant,
                          account: account,
                          instruction: 'Use [@Add Note](tool://add_contact_note) and [@Fetch Order](tool://custom_fetch-order)')

        tool_names = scenario.send(:agent_tools).map(&:name)
        expect(tool_names).to contain_exactly(
          'captain--tools--faq_lookup', 'captain--tools--handoff', 'custom_fetch-order', 'captain--tools--add_contact_note'
        )
      end

      it 'excludes disabled custom tools from execution' do
        custom_tool = create(:captain_custom_tool, account: account, slug: 'custom_fetch-order', enabled: true)
        scenario = create(:captain_scenario,
                          assistant: assistant,
                          account: account,
                          instruction: 'Use [@Fetch Order](tool://custom_fetch-order)')

        custom_tool.update!(enabled: false)

        expect(scenario.send(:agent_tools).map(&:name)).not_to include('custom_fetch-order')
      end
    end
  end

  describe 'built-in actions with fixed parameters' do
    let(:account) { create(:account) }
    let(:assistant) { create(:captain_assistant, account: account) }
    let(:fixed_tool_class) do
      Class.new(Captain::Tools::BuiltInActionTool) do
        description 'Saves a value on the contact'
        fixed_param :key
        param :value, type: 'string', desc: 'The value to save'

        def self.fixed_summary(_assistant, params) = "saves the contact's #{params['key'].humanize}"

        def self.validate_fixed_params(_assistant, params)
          params['key'] == 'missing_key' ? ['no contact attribute missing_key'] : []
        end

        def perform(_tool_context, value:) = "saved #{fixed(:key)}=#{value}"
      end
    end

    before do
      stub_const('Captain::Tools::SaveThingTool', fixed_tool_class)
      [described_class, Captain::Assistant].each do |klass|
        allow(klass).to receive(:built_in_tool_ids).and_return(%w[save_thing add_contact_note])
        allow(klass).to receive(:built_in_agent_tools).and_return(
          [{ id: 'save_thing', title: 'Save a value', description: 'Saves a value' },
           { id: 'add_contact_note', title: 'Add Contact Note', description: 'Add a note' }]
        )
      end
    end

    it 'stores the tool id once and gives each reference its own named tool' do
      scenario = create(:captain_scenario, assistant: assistant, account: account,
                                           instruction: 'Save [@Size](tool://save_thing?key=company_size) and [@Plan](tool://save_thing?key=plan)')

      expect(scenario.tools).to eq(['save_thing'])
      expect(scenario.send(:resolved_tools).pluck(:id)).to eq(%w[save_thing__company_size save_thing__plan])
      expect(scenario.send(:agent_tools).map(&:name)).to include(
        'captain--tools--save_thing__company_size', 'captain--tools--save_thing__plan'
      )
    end

    it 'keeps fixed params out of the schema the model fills' do
      scenario = create(:captain_scenario, assistant: assistant, account: account,
                                           instruction: 'Save [@Size](tool://save_thing?key=company_size)')
      tool = scenario.send(:agent_tools).find { |item| item.name == 'captain--tools--save_thing__company_size' }

      expect(tool.parameters.keys).to eq([:value])
      expect(tool.description).to eq("Saves a value on the contact. Saves the contact's Company size")
      expect(tool.perform(nil, value: '40')).to eq('saved company_size=40')
    end

    it 'names the parameterised tool in the instruction' do
      scenario = create(:captain_scenario, assistant: assistant, account: account,
                                           instruction: 'Save [@Size](tool://save_thing?key=company_size), then [@Note](tool://add_contact_note).')

      expect(scenario.send(:resolved_instructions)).to eq(
        "Save `save_thing__company_size` tool (saves the contact's Company size), then `add_contact_note` tool."
      )
    end

    it 'caps long tool names and keeps them unique' do
      long_a = 'a' * 80
      long_b = "#{'a' * 79}b"

      names = [long_a, long_b].map { |key| fixed_tool_class.reference_key('key' => key) }

      expect(names.uniq.size).to eq(2)
      expect(names.map { |name| "captain--tools--#{name}".length }).to all(be <= 60)
    end

    it 'rejects an unknown fixed value, a missing param and an unknown param' do
      scenario = build(:captain_scenario, assistant: assistant, account: account,
                                          instruction: '[@A](tool://save_thing?key=missing_key) [@B](tool://save_thing) [@C](tool://save_thing?x=1)')

      expect(scenario).not_to be_valid
      expect(scenario.errors[:instruction]).to contain_exactly(
        'no contact attribute missing_key', 'save_thing needs key', 'save_thing has no parameter x'
      )
    end

    it 'rejects fixed params on a tool that takes none' do
      scenario = build(:captain_scenario, assistant: assistant, account: account, instruction: '[@Note](tool://add_contact_note?key=a)')

      expect(scenario).not_to be_valid
      expect(scenario.errors[:instruction]).to include("add_contact_note doesn't take fixed parameters")
    end
  end

  describe 'factory' do
    it 'creates a valid scenario with associations' do
      account = create(:account)
      assistant = create(:captain_assistant, account: account)
      scenario = build(:captain_scenario, assistant: assistant, account: account)
      expect(scenario).to be_valid
    end

    it 'creates a scenario with all required attributes' do
      scenario = create(:captain_scenario)
      expect(scenario.title).to be_present
      expect(scenario.description).to be_present
      expect(scenario.instruction).to be_present
      expect(scenario.enabled).to be true
      expect(scenario.assistant).to be_present
      expect(scenario.account).to be_present
    end
  end

  describe '#agent_instructions' do
    let(:account) { create(:account) }
    let(:assistant) { create(:captain_assistant, account: account) }
    let(:scenario) { create(:captain_scenario, assistant: assistant, account: account) }

    it 'carries the AI agent off-limits message into the scenario prompt' do
      assistant.update!(config: assistant.config.merge('off_limits_message' => 'I can only help with Acme orders.'))

      expect(scenario.agent_instructions).to include('# Declining', '"I can only help with Acme orders."')
    end

    it 'renders commerce rules when shopify tools are available' do
      allow(assistant).to receive(:shopify_catalog_tools_available?).and_return(true)

      instructions = scenario.agent_instructions

      expect(instructions).to include('# Commerce Rules')
      expect(instructions).to include('Use product search for discovery')
    end

    it 'omits commerce rules when shopify tools are not available' do
      allow(assistant).to receive(:shopify_catalog_tools_available?).and_return(false)
      allow(assistant).to receive(:shopify_order_tracking_available?).and_return(false)

      instructions = scenario.agent_instructions

      expect(instructions).not_to include('# Commerce Rules')
    end
  end
end
