class Captain::Conversation::OwnershipService
  HUMAN_ACTIVE_LABEL = 'human-active'.freeze
  NEEDS_HUMAN_LABEL = 'needs-human'.freeze
  WAITING_INSTRUCTION = 'A colleague has been asked to join this chat but has not written yet. Keep helping with what you can answer. ' \
                        'Don\'t hand off again or promise a response time. When they ask for a person or when someone will answer, say warmly ' \
                        'that the team knows and will write here, and that they can keep sending details. Never call it a handoff.'.freeze
  CONTACT_FORM_INSTRUCTION = 'There is no email address yet, so the team cannot answer once the visitor leaves. When what they want needs the ' \
                             'team, such as talking to a person, a quote, delivery to their country or a fact you could not confirm, say in one ' \
                             'short sentence that the answer can reach them by email, and set show_contact_form to true.'.freeze
  NO_CONTACT_FORM_INSTRUCTION = 'Do not ask for contact details so the team can follow up. An order lookup may still need the checkout email.'.freeze
  RETURNED_TO_AI_INSTRUCTION = 'A previous human handoff is complete; continue naturally.'.freeze

  attr_reader :conversation, :assistant

  def initialize(conversation:, assistant: nil)
    @conversation = conversation
    @assistant = assistant || conversation&.inbox&.captain_assistant
  end

  def may_reply?
    return false unless eligible_state?

    conversation.pending? || waiting?
  end

  def waiting?
    return false unless eligible_state?
    return false unless conversation.open?
    return false unless continue_while_waiting?

    !human_taken_over?
  end

  # contact_form: whether this reply can show the contact form (true or false), nil where replies have no such field.
  def prompt_instruction(contact_form: nil)
    if waiting?
      return [WAITING_INSTRUCTION, contact_form ? CONTACT_FORM_INSTRUCTION : NO_CONTACT_FORM_INSTRUCTION].join(' ') unless contact_form.nil?

      instruction = WAITING_INSTRUCTION
      if contact_details_missing? && unsubmitted_turns_count >= 2
        instruction += ' The visitor has not yet provided their email or contact details. ' \
                       'If they keep chatting, gently remind them in follow_up (kind next_step) ' \
                       'that they can share their contact details in the form above or right here in chat so our team can follow up.'
      end
      instruction
    elsif returned_to_ai?
      RETURNED_TO_AI_INSTRUCTION
    end
  end

  def contact_details_missing?
    contact = conversation&.contact
    contact.blank? || contact.email.blank?
  end

  def unsubmitted_turns_count
    Captain::Conversation::ContactCaptureService.new(
      conversation: conversation,
      assistant: assistant
    ).unsubmitted_turns_count
  end

  def human_taken_over?
    return false if conversation.blank?

    human_active_label? || human_public_reply?
  end

  def human_active_label?
    labels = conversation.label_list.to_a
    labels.include?(HUMAN_ACTIVE_LABEL) || conversation.cached_label_list_array.include?(HUMAN_ACTIVE_LABEL)
  end

  def needs_human_label?
    return false if conversation.blank?

    labels = conversation.label_list.to_a
    labels.include?(NEEDS_HUMAN_LABEL) || conversation.cached_label_list_array&.include?(NEEDS_HUMAN_LABEL)
  end

  def add_needs_human_label!
    return if conversation.blank?
    return if needs_human_label?

    conversation.add_labels(NEEDS_HUMAN_LABEL)
  end

  def clear_needs_human_label!
    return if conversation.blank?

    current_labels = conversation.label_list.to_a
    return unless current_labels.include?(NEEDS_HUMAN_LABEL)

    conversation.update_labels(current_labels - [NEEDS_HUMAN_LABEL])
  end

  def human_public_reply?
    since_time = returned_to_ai_at || conversation.status_changed_at || conversation.created_at
    conversation.messages
                .where(message_type: :outgoing, private: false, sender_type: 'User')
                .exists?(['messages.created_at >= ?', since_time])
  end

  # An agent takes the conversation from Captain: it is opened and assigned to them,
  # and marked human-active so Captain stops answering while it waits.
  def take_over!(user)
    conversation.with_lock do
      conversation.update!(status: :open, assignee: user, ai_assignee: nil)
      record_human_takeover!
    end
  end

  def record_human_takeover!
    return if conversation.blank? || assistant.blank?
    return unless captain_configured_for_inbox?
    return unless continue_while_waiting?
    return unless conversation.open?
    return if human_active_label?

    conversation.add_labels(HUMAN_ACTIVE_LABEL)
  end

  def handle_returned_to_ai!
    return if conversation.blank? || assistant.blank?
    return unless captain_configured_for_inbox?

    clear_handoff_labels!
    reset_contact_form_guard!
    set_returned_to_ai_flag!
  end

  def handle_resolved!
    return if conversation.blank?

    clear_handoff_labels!
    reset_contact_form_guard!
    clear_returned_to_ai_attributes!
  end

  def returned_to_ai?
    return false if conversation.blank?

    custom_attributes['captain_returned_to_ai'] == true
  end

  def clear_returned_to_ai_flag!
    return if conversation.blank?
    return unless custom_attributes.key?('captain_returned_to_ai')

    attrs = custom_attributes.dup
    attrs.delete('captain_returned_to_ai')
    conversation.update!(custom_attributes: attrs)
  end

  def clear_returned_to_ai_attributes!
    return if conversation.blank?
    return unless custom_attributes.key?('captain_returned_to_ai') || custom_attributes.key?('captain_returned_to_ai_at')

    attrs = custom_attributes.dup
    attrs.delete('captain_returned_to_ai')
    attrs.delete('captain_returned_to_ai_at')
    conversation.update!(custom_attributes: attrs)
  end

  private

  def eligible_state?
    return false if conversation.blank? || assistant.blank?
    return false unless conversation.account.ai_reply_allowed?(conversation)
    return false unless captain_configured_for_inbox?
    return false if conversation.resolved? || conversation.snoozed?

    true
  end

  def continue_while_waiting?
    assistant.continue_while_waiting?
  end

  def captain_configured_for_inbox?
    inbox = conversation.inbox
    return true if inbox.blank? || (inbox.captain_inbox.blank? && inbox.captain_assistant.blank?)

    inbox.captain_inbox&.captain_assistant_id == assistant.id || inbox.captain_assistant == assistant
  end

  def custom_attributes
    conversation.custom_attributes.is_a?(Hash) ? conversation.custom_attributes : {}
  end

  def returned_to_ai_at
    timestamp = custom_attributes['captain_returned_to_ai_at']
    Time.zone.parse(timestamp) if timestamp.present?
  rescue StandardError
    nil
  end

  def set_returned_to_ai_flag!
    attrs = custom_attributes.dup
    attrs['captain_returned_to_ai'] = true
    attrs['captain_returned_to_ai_at'] = Time.current.iso8601
    conversation.update!(custom_attributes: attrs)
  end

  def clear_human_active_label!
    current_labels = conversation.label_list.to_a
    return unless current_labels.include?(HUMAN_ACTIVE_LABEL)

    conversation.update_labels(current_labels - [HUMAN_ACTIVE_LABEL])
  end

  def reset_contact_form_guard!
    Captain::Conversation::ContactCaptureService.new(conversation: conversation, assistant: assistant).reset_form_guard!
  end

  def clear_handoff_labels!
    return if conversation.blank?

    current_labels = conversation.label_list.to_a
    to_remove = [HUMAN_ACTIVE_LABEL, NEEDS_HUMAN_LABEL]
    remaining = current_labels - to_remove
    return if current_labels == remaining

    conversation.update_labels(remaining)
  end
end
