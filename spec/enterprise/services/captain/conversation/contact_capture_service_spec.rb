require 'rails_helper'

RSpec.describe Captain::Conversation::ContactCaptureService, type: :service do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:assistant) { create(:captain_assistant, account: account) }
  let(:contact) { create(:contact, account: account, name: 'Visitor 1', email: nil) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, contact: contact) }
  let(:service) { described_class.new(conversation: conversation, assistant: assistant) }

  before do
    allow(inbox).to receive(:captain_assistant).and_return(assistant)
    allow(Redis::Alfred).to receive(:set).and_return('OK')
  end

  it 'ships the handoff and business follow-up form copy in every enabled language' do
    keys = Captain::LocalizedMessages::FORM_COPY_KEYS + %w[
      captain.leads.followup_form captain.leads.followup_submit captain.leads.followup_saved
    ]
    missing = I18n.available_locales.flat_map do |locale|
      keys.reject { |key| I18n.exists?(key, locale, fallback: false) }.map { |key| "#{locale}: #{key}" }
    end

    expect(missing).to be_empty
  end

  describe '.extract_email' do
    it 'extracts and normalizes a valid email from text' do
      expect(described_class.extract_email('Hello, my email is User@Example.COM please contact me')).to eq('user@example.com')
    end

    it 'returns nil for text without valid email' do
      expect(described_class.extract_email('Hello world no email here')).to be_nil
      expect(described_class.extract_email(nil)).to be_nil
    end
  end

  describe '.missing_name?' do
    it 'returns true for blank or short names' do
      expect(described_class.missing_name?(nil)).to be true
      expect(described_class.missing_name?(build(:contact, name: ''))).to be true
      expect(described_class.missing_name?(build(:contact, name: 'A'))).to be true
    end

    it 'returns true for placeholder names' do
      %w[visitor Guest ANONYMOUS unknown Contact Customer].each do |placeholder|
        expect(described_class.missing_name?(build(:contact, name: placeholder))).to be true
      end
      expect(described_class.missing_name?(build(:contact, name: 'Guest 42'))).to be true
      expect(described_class.missing_name?(build(:contact, name: 'Customer #12'))).to be true
    end

    it 'returns true for Haikunator generated names' do
      expect(described_class.missing_name?(build(:contact, name: 'damp-water-56'))).to be true
      expect(described_class.missing_name?(build(:contact, name: 'autumn-resonance-422'))).to be true
    end

    it 'returns false for legitimate customer names' do
      expect(described_class.missing_name?(build(:contact, name: 'Stefan Yoshovski'))).to be false
      expect(described_class.missing_name?(build(:contact, name: 'Jane'))).to be false
      expect(described_class.missing_name?(build(:contact, name: 'Bo'))).to be false
    end
  end

  describe '.missing_email?' do
    it 'returns true when contact has no email' do
      expect(described_class.missing_email?(build(:contact, email: nil))).to be true
      expect(described_class.missing_email?(build(:contact, email: ''))).to be true
    end

    it 'returns false when contact has an email' do
      expect(described_class.missing_email?(build(:contact, email: 'test@example.com'))).to be false
    end

    it 'returns false when an email is present in the triggering message' do
      message = build(:message, content: 'Can I talk to someone? email: typed@example.com')
      expect(described_class.missing_email?(build(:contact, email: nil), triggering_message: message)).to be false
    end
  end

  describe '#capture_typed_email!' do
    let(:incoming_message) do
      create(
        :message,
        conversation: conversation,
        account: account,
        inbox: inbox,
        sender: contact,
        message_type: :incoming,
        content: 'My email is typed@example.com'
      )
    end

    it 'saves the typed email to the contact' do
      expect { service.capture_typed_email!(incoming_message) }
        .to change { contact.reload.email }.from(nil).to('typed@example.com')
    end

    it 'does not save or merge if the email already belongs to another contact in the account' do
      create(:contact, account: account, email: 'typed@example.com')

      expect { service.capture_typed_email!(incoming_message) }
        .not_to(change { contact.reload.email })
    end

    it 'ignores outgoing messages' do
      outgoing = create(:message, conversation: conversation, account: account, inbox: inbox,
                                  message_type: :outgoing, content: 'Email is typed@example.com')
      expect { service.capture_typed_email!(outgoing) }
        .not_to(change { contact.reload.email })
    end
  end

  describe '#post_form_if_needed!' do
    {
      it: ['Potete aiutarmi con la spedizione del mio ordine?', 'Invia', 'Indirizzo email', 'Grazie, abbiamo salvato i tuoi recapiti.'],
      es: ['¿Puedes ayudarme con la entrega de mi pedido?', 'Enviar', 'Correo electrónico', 'Gracias, hemos guardado tus datos de contacto.']
    }.each do |locale, (text, submit, email_label, acknowledgement)|
      it "uses the #{locale} catalog for handoff and acknowledges in the posted form language" do
        triggering_message = build(:message, message_type: :incoming, content: text)
        form = service.post_form_if_needed!(triggering_message: triggering_message)

        expect(form.content).to eq(I18n.t('captain.contact_form.handoff_prompt', locale: locale))
        expect(form.content_attributes).to include('contact_form_locale' => locale.to_s, 'button_label' => submit)
        expect(form.items.last).to include('name' => 'email', 'label' => email_label)
        expect(form.items.last['pattern_error']).to eq(I18n.t('captain.contact_form.invalid_field', locale: locale))

        form.update!(submitted_values: [{ 'name' => 'email', 'value' => 'ada@example.com' }])
        I18n.with_locale(:en) { service.handle_form_submission!(form) }

        expect(conversation.messages.outgoing.last.content).to start_with(acknowledgement)
      end
    end

    context 'with configured contact fields' do
      before do
        assistant.update!(config: {
                            handoff_form_message: 'Where can our team reach you?',
                            handoff_collect_name: false,
                            handoff_collect_phone: true
                          })
        contact.update!(phone_number: nil)
      end

      it 'uses the custom message, keeps email required and asks for phone instead of name' do
        message = service.post_form_if_needed!
        expect(message.content).to eq('Where can our team reach you?')
        items = message.content_attributes['items']
        expect(items.pluck('name')).to eq(%w[email phone_number])
        expect(items).to all(include('required' => true))
        expect(items.last['type']).to eq('tel')
      end

      it 'does not ask for saved details or a disabled name' do
        contact.update!(email: 'saved@example.com', phone_number: '+34612345678')
        expect(service.post_form_if_needed!).to be_nil
      end
    end

    context 'when both name and email are missing' do
      it 'posts a form with both Name and Email fields' do
        expect(Redis::Alfred).to receive(:set)
          .with("captain:contact_form:#{conversation.id}:email_name", 1, nx: true, ex: 7.days.to_i)
          .and_return('OK')

        form_message = nil
        expect do
          form_message = service.post_form_if_needed!
        end.to change(conversation.messages, :count).by(1)

        expect(form_message.content_type).to eq('form')
        expect(form_message.content).to eq(described_class::FORM_TEXT)
        items = form_message.content_attributes['items']
        expect(items.map { |i| i['name'] }).to contain_exactly('name', 'email')
        expect(form_message.preserve_waiting_since).to be(true)
      end
    end

    it 'shows the form a moment after the reply it belongs to, never after a message of the visitor' do
      create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :outgoing, sender: assistant,
                       additional_attributes: { 'captain_reply_id' => 'reply', 'captain_reveal_offset_ms' => 1000 })
      expect(service.post_form_if_needed!.additional_attributes).to include('captain_reply_id' => 'reply', 'captain_reveal_offset_ms' => 2000)

      create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :incoming, sender: contact)
      expect(service.post_form_if_needed!.additional_attributes).not_to have_key('captain_reveal_offset_ms')
    end

    it 'tells the website widget that a form left empty may get a follow-up, only when asked to and on no other channel' do
      expect(service.post_form_if_needed!.additional_attributes).to eq('agent_name' => assistant.agent_name)
      expect(service.post_form_if_needed!(follow_up: true).additional_attributes).to include(
        'agent_name' => assistant.agent_name, 'captain_reply_final' => true, 'captain_attention_intent' => 'answer_complete'
      )

      other = create(:conversation, account: account, contact: contact, inbox: create(:channel_api, account: account).inbox)
      form = described_class.new(conversation: other, assistant: assistant).post_form_if_needed!(follow_up: true)
      expect(form.additional_attributes).to eq('agent_name' => assistant.agent_name)
    end

    context 'when only name is missing' do
      before { contact.update!(email: 'existing@example.com') }

      it 'posts a form with only the Name field' do
        expect(Redis::Alfred).to receive(:set)
          .with("captain:contact_form:#{conversation.id}:name", 1, nx: true, ex: 7.days.to_i)
          .and_return('OK')

        form_message = service.post_form_if_needed!
        items = form_message.content_attributes['items']
        expect(items.map { |i| i['name'] }).to eq(['name'])
      end
    end

    context 'when only email is missing' do
      before { contact.update!(name: 'Stefan Yoshovski') }

      it 'posts a form with only the Email field' do
        expect(Redis::Alfred).to receive(:set)
          .with("captain:contact_form:#{conversation.id}:email", 1, nx: true, ex: 7.days.to_i)
          .and_return('OK')

        form_message = service.post_form_if_needed!
        items = form_message.content_attributes['items']
        expect(items.map { |i| i['name'] }).to eq(['email'])
      end

      it 'still asks for the address after a click below a text with the address of the shop' do
        clicked = create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :outgoing, sender: assistant,
                                   content: 'Write to support@example.com, or shall I connect you?')
        form = service.post_form_if_needed!(triggering_message: clicked)

        expect(form.content_attributes['items'].pluck('name')).to include('email')
      end

      it 'does not post the form if the triggering message contains an email' do
        msg = build(:message, content: 'Handoff please, my email is stefan@example.com')
        expect(service.post_form_if_needed!(triggering_message: msg)).to be_nil
      end
    end

    context 'when neither is missing' do
      before do
        contact.update!(name: 'Stefan Yoshovski', email: 'stefan@example.com')
      end

      it 'does not post any form' do
        expect do
          expect(service.post_form_if_needed!).to be_nil
        end.not_to change(conversation.messages, :count)
      end
    end

    context 'when guard key is already set in Redis' do
      it 'does not repeat the form for the same combination of missing fields' do
        allow(Redis::Alfred).to receive(:set).and_return(nil)

        expect do
          expect(service.post_form_if_needed!).to be_nil
        end.not_to change(conversation.messages, :count)
      end
    end
  end

  describe '#reset_form_guard!' do
    it 'clears the guard for every combination of missing fields' do
      allow(Redis::Alfred).to receive(:delete)

      service.reset_form_guard!

      %w[name email email_name phone_number name_phone_number email_phone_number email_name_phone_number].each do |fields|
        expect(Redis::Alfred).to have_received(:delete).with("captain:contact_form:#{conversation.id}:#{fields}")
      end
    end
  end

  describe '#handle_form_submission!' do
    let!(:form_message) do
      create(
        :message,
        conversation: conversation,
        account: account,
        inbox: inbox,
        content_type: :form,
        message_type: :outgoing,
        content: described_class::FORM_TEXT,
        content_attributes: {
          'type' => 'contact_capture',
          'items' => [
            { 'name' => 'name', 'label' => 'Name', 'type' => 'text' },
            { 'name' => 'email', 'label' => 'Email', 'type' => 'email' },
            { 'name' => 'phone_number', 'label' => 'Phone number', 'type' => 'tel' }
          ],
          'submitted_values' => [
            { 'name' => 'name', 'value' => 'Stefan Yoshovski' },
            { 'name' => 'email', 'value' => 'stefan@example.com' },
            { 'name' => 'phone_number', 'value' => '+34612345678' }
          ]
        }
      )
    end

    it 'saves submitted details to contact and replies with acknowledgement' do
      waiting_since = 10.minutes.ago
      conversation.update!(waiting_since: waiting_since)

      result = service.handle_form_submission!(form_message)
      expect(result).to be true

      contact.reload
      expect(contact.name).to eq('Stefan Yoshovski')
      expect(contact.email).to eq('stefan@example.com')
      expect(contact.phone_number).to eq('+34612345678')

      acknowledgement = conversation.messages.outgoing.last
      expect(acknowledgement.content).to eq(I18n.t('captain.contact_form.handoff_saved', locale: :en))
      expect(conversation.reload.waiting_since).to be_within(1.second).of(waiting_since)
      expect(form_message.reload.content_attributes['contact_details_saved']).to be true
    end

    it 'does not overwrite or merge if email exists on another contact' do
      create(:contact, account: account, email: 'stefan@example.com')

      service.handle_form_submission!(form_message)
      contact.reload
      expect(contact.name).to eq('Stefan Yoshovski')
      expect(contact.email).to be_nil
    end

    it 'does not process a second time for the same message' do
      service.handle_form_submission!(form_message)

      expect do
        result = service.handle_form_submission!(form_message.reload)
        expect(result).to be false
      end.not_to change(conversation.messages, :count)
    end
  end

  describe '#unsubmitted_turns_count' do
    let!(:form_msg) do
      create(:message, conversation: conversation, account: account, inbox: inbox,
                       content_type: :form, message_type: :outgoing,
                       content_attributes: {
                         'type' => 'contact_capture',
                         'items' => [{ 'name' => 'email', 'type' => 'email', 'label' => 'Email' }]
                       })
    end

    it 'returns 0 when no customer messages have arrived since the form' do
      expect(service.unsubmitted_turns_count).to eq(0)
    end

    it 'counts incoming customer messages sent after the form' do
      create(:message, conversation: conversation, account: account, inbox: inbox,
                       message_type: :incoming, content: 'Can you help?')
      create(:message, conversation: conversation, account: account, inbox: inbox,
                       message_type: :incoming, content: 'Also shipping price?')

      expect(service.unsubmitted_turns_count).to eq(2)
    end

    it 'returns 0 if the form was already submitted' do
      form_msg.update!(content_attributes: form_msg.content_attributes.merge(
        'submitted_values' => [{ 'name' => 'email', 'value' => 'test@example.com' }]
      ))
      create(:message, conversation: conversation, account: account, inbox: inbox,
                       message_type: :incoming, content: 'Can you help?')

      expect(service.unsubmitted_turns_count).to eq(0)
    end

    it 'resets form guard and reposts form when unsubmitted_turns_count >= 4' do
      4.times do |i|
        create(:message, conversation: conversation, account: account, inbox: inbox,
                         message_type: :incoming, content: "Question #{i}")
      end

      expect(service).to receive(:reset_form_guard!).and_call_original
      allow(Redis::Alfred).to receive(:set).and_return('OK')

      expect { service.post_form_if_needed! }.to change(conversation.messages, :count).by(1)
    end
  end

  describe '#show_form_again!' do
    def write(text)
      create(:message, conversation: conversation, account: account, inbox: inbox, message_type: :incoming,
                       sender: conversation.contact, content: text)
    end

    def forms = conversation.messages.where(content_type: :form)

    before { conversation.contact.update!(email: nil) }

    it 'returns after two more messages of the visitor, three times at most' do
      service.post_form_if_needed!
      write('Do you have batteries?')
      expect(service.show_form_again!).to be_nil

      write('And what does shipping to Kosovo cost?')
      expect { service.show_form_again! }.to change(forms, :count).from(1).to(2)

      4.times do
        write('Still there?')
        service.show_form_again!
      end
      expect(forms.count).to eq(3)
    end

    it 'stays away when the visitor typed an address that another contact has' do
      create(:contact, account: account, email: 'ann@example.com')
      service.capture_typed_email!(write('Please write to ann@example.com'))
      write('And what does shipping cost?')

      expect(conversation.contact.reload.email).to be_nil
      expect(service).not_to be_may_show_form_again
    end

    it 'leaves a lead form that is still open alone' do
      allow(Captain::Leads::FollowupFormService).to receive(:new).and_return(instance_double(Captain::Leads::FollowupFormService, pending?: true))

      expect(service).not_to be_may_show_form_again
    end

    it 'stays away once an address is known, and after a refusal' do
      expect(service).to be_may_show_form_again
      conversation.contact.update!(email: 'ann@example.com')
      expect(service).not_to be_may_show_form_again

      conversation.contact.update!(email: nil)
      write('No emails please')
      expect(service).not_to be_may_show_form_again
    end
  end
end
