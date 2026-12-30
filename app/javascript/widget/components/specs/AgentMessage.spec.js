import { shallowMount } from '@vue/test-utils';
import AgentMessage from '../AgentMessage.vue';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import { emitter } from 'shared/helpers/mitt';

const answered = {
  id: 7,
  message_type: 1,
  content: 'What will you use the drone for?',
  content_type: 'input_select',
  content_attributes: {
    submit_value: true,
    items: [{ title: 'Mapping', value: 'I need a drone for mapping.' }],
    submitted_values: [
      { title: 'Mapping', value: 'I need a drone for mapping.' },
    ],
  },
};

const mountAnswered = () =>
  shallowMount(AgentMessage, {
    props: { message: answered },
    global: {
      mocks: { $t: key => key, $store: { getters: {}, dispatch: vi.fn() } },
      stubs: { UserMessage: false, MessageReplyButton: false },
    },
  });

describe('AgentMessage with a clicked answer', () => {
  beforeEach(() => {
    window.chatwootWebChannel = { enabledFeatures: [] };
  });

  it('gives the question and the answer their own hover area', () => {
    const wrapper = mountAnswered();
    const answer = wrapper.find('.user-message-wrap');

    expect(answer.classes()).toContain('group');
    // A shared parent with this class would show both reply buttons at once.
    expect(answer.element.parentElement.closest('.group')).toBeNull();
    expect(wrapper.find('.agent-message').classes()).toContain('group');
  });

  it('replies to the clicked answer like to any message', async () => {
    const replies = vi.fn();
    emitter.on(BUS_EVENTS.TOGGLE_REPLY_TO_MESSAGE, replies);
    await mountAnswered().find('.user-message-wrap button').trigger('click');

    expect(replies).toHaveBeenCalledWith({
      id: 7,
      content: 'I need a drone for mapping.',
    });
  });
});
