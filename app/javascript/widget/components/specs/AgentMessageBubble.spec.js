import { reactive } from 'vue';
import { mount } from '@vue/test-utils';
import AgentMessageBubble from '../AgentMessageBubble.vue';
import { attentionState } from 'widget/helpers/attentionState';

const mountBubble = message =>
  mount(AgentMessageBubble, {
    props: {
      message,
      contentType: 'input_select',
      messageType: 1,
      messageId: 1,
      messageContentAttributes: {
        items: [{ title: 'Track order', value: 'Where is my order?' }],
      },
    },
    global: {
      mocks: { $t: key => key, $store: { dispatch: vi.fn() } },
      directives: {
        dompurifyHtml: (element, binding) => {
          element.innerHTML = binding.value;
        },
      },
    },
  });

describe('AgentMessageBubble with suggestion buttons', () => {
  it('shows links in the reply and hides expired suggestion buttons', async () => {
    const wrapper = mountBubble(
      'Read the [shipping guide](https://example.com/shipping).'
    );

    const link = wrapper.find('a[href="https://example.com/shipping"]');
    expect(link.exists()).toBe(true);
    expect(link.text()).toBe('shipping guide');
    expect(wrapper.text()).toContain('Track order');
    await wrapper.setProps({ hideOptions: true });
    expect(wrapper.text()).not.toContain('Track order');
    expect(wrapper.find('.option-button').exists()).toBe(false);
    expect(
      wrapper.find('a[href="https://example.com/shipping"]').exists()
    ).toBe(true);
  });

  it('renders knowledge videos and screenshots alongside the answer', () => {
    const wrapper = mountBubble(
      'Here is how.\n[Watch: setup](https://www.youtube.com/watch?v=abc123xyz)\n' +
        '[Screenshot: The service account permissions](https://example.com/setup.png)'
    );

    expect(wrapper.find('.message-content').text()).toBe('Here is how.');
    expect(wrapper.findComponent({ name: 'MessageVideo' }).exists()).toBe(true);
    expect(wrapper.find('figure img').attributes('src')).toBe(
      'https://example.com/setup.png'
    );
    expect(wrapper.find('figure img').attributes('alt')).toBe(
      'The service account permissions'
    );
  });
});

describe('AgentMessageBubble with a contact form', () => {
  const form = { type: 'contact_capture', items: [] };
  const mountForm = (messages, attributes = form) =>
    mount(AgentMessageBubble, {
      props: {
        message: 'Leave your email and we will answer there.',
        contentType: 'form',
        messageType: 1,
        messageId: 5,
        messageContentAttributes: attributes,
      },
      global: {
        mocks: {
          $t: key => key,
          $store: { getters: { 'conversation/getConversation': messages } },
        },
        stubs: { ChatForm: true },
      },
    });

  it('keeps only the newest form open', () => {
    const current = { 5: { id: 5, content_attributes: form } };
    expect(
      mountForm(current).findComponent({ name: 'ChatForm' }).exists()
    ).toBe(true);

    const replaced = mountForm({
      ...current,
      9: { id: 9, content_attributes: form },
    });
    expect(replaced.findComponent({ name: 'ChatForm' }).exists()).toBe(false);
    expect(replaced.text()).toContain('Leave your email');
  });

  it('never takes away a form the visitor is filling in, nor one with another purpose', async () => {
    const newer = { 9: { id: 9, content_attributes: form } };
    const lead = mountForm(newer, { ...form, purpose: 'business_followup' });
    expect(lead.findComponent({ name: 'ChatForm' }).exists()).toBe(true);

    const formAfterNewer = async start => {
      const messages = reactive({});
      const wrapper = mountForm(messages);
      if (start)
        wrapper.findComponent({ name: 'ChatForm' }).vm.$emit('started');
      Object.assign(messages, newer);
      await wrapper.vm.$nextTick();
      return wrapper.findComponent({ name: 'ChatForm' }).exists();
    };
    expect(await formAfterNewer(false)).toBe(false);
    expect(attentionState.startedFormId).toBeNull();
    expect(await formAfterNewer(true)).toBe(true);
    expect(attentionState.startedFormId).toBe(5);
  });
});
