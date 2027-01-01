import { shallowMount } from '@vue/test-utils';
import { reactive, nextTick } from 'vue';
import ConversationWrap from '../ConversationWrap.vue';

vi.mock('widget/composables/useDarkMode', () => ({
  useDarkMode: () => ({ darkMode: 'light' }),
}));

const WINDOW = 400;
const at = seconds => 1798694000 + seconds;
const visitor = (id, seconds) => ({
  id,
  message_type: 0,
  created_at: at(seconds),
});
const bot = (id, seconds, reply, attributes = {}) => ({
  id,
  message_type: 1,
  created_at: at(seconds),
  additional_attributes: { captain_reply_id: reply },
  ...attributes,
});

// Every message is as tall as its `tall` says (300 pixels by default), one below the other.
const openChat = async messages => {
  const state = reactive({
    messages: [...messages],
    typing: false,
    fetching: false,
    allLoaded: true,
  });
  const height = message => message.tall || 300;
  let chat = null;
  // Only what is drawn has a height: the component measures itself before and after an update.
  const drawn = tag => chat.getElementsByTagName(tag).length;
  const total = () =>
    state.messages
      .slice(0, drawn('chat-message-stub'))
      .reduce((sum, message) => sum + height(message), 0) +
    drawn('agent-typing-bubble-stub') * 60 +
    drawn('spinner-stub') * 24;
  const topOf = id => {
    const index = state.messages.findIndex(message => message.id === id);
    return state.messages
      .slice(0, index)
      .reduce((sum, message) => sum + height(message), 0);
  };
  const Host = {
    components: { ConversationWrap },
    data: () => ({ state }),
    template:
      '<ConversationWrap :grouped-messages="[{ date: `1`, messages: state.messages }]" />',
  };
  const getters = {
    'conversation/getEarliestMessage': () => state.messages[0],
    'conversation/getLastMessage': () => state.messages.at(-1),
    'conversation/getAllMessagesLoaded': () => state.allLoaded,
    'conversation/getIsFetchingList': () => state.fetching,
    'conversation/getIsCreating': () => false,
    'appConfig/getWelcomeTagline': () => '',
    'conversation/getConversationSize': () => state.messages.length,
    'conversation/getIsAgentTyping': () => state.typing,
    'conversationAttributes/getConversationParams': () => ({ status: 'open' }),
  };
  const $store = {
    state: { campaign: {} },
    getters: Object.defineProperties(
      {},
      Object.fromEntries(
        Object.entries(getters).map(([key, get]) => [
          key,
          { get, enumerable: true },
        ])
      )
    ),
    dispatch: vi.fn(),
    _modulesNamespaceMap: {
      'conversation/': { context: { dispatch: vi.fn() } },
    },
  };
  const wrapper = shallowMount(Host, {
    global: {
      mocks: { $store, $t: key => key },
      directives: { dompurifyHtml: {} },
      stubs: { ConversationWrap: false },
    },
  });
  const component = wrapper.findComponent(ConversationWrap);
  chat = component.element;
  // Like a browser: never above the first or below the last pixel.
  let scrolled = 0;
  Object.defineProperties(chat, {
    scrollHeight: { get: total },
    clientHeight: { get: () => WINDOW },
    scrollTop: {
      get: () => scrolled,
      set: value => {
        scrolled = Math.max(0, Math.min(value, total() - WINDOW));
      },
    },
  });
  chat.getBoundingClientRect = () => ({ top: 0 });
  chat.querySelector = selector => ({
    getBoundingClientRect: () => ({
      top: topOf(Number(selector.replace('#cwmsg-', ''))) - chat.scrollTop,
    }),
  });
  await nextTick();
  // It was drawn before it had a height.
  component.vm.scrollToBottom();
  return {
    chat,
    topOf,
    end: () => Math.max(0, total() - WINDOW),
    receive: async (message, { above = false } = {}) => {
      if (above) state.messages.unshift(message);
      else state.messages.push(message);
      await nextTick();
    },
    set: async changes => {
      Object.assign(state, changes);
      await nextTick();
    },
  };
};

describe('ConversationWrap scrolling', () => {
  it('shows a follow-up at the bottom instead of going back to the answer before it', async () => {
    const { chat, end, topOf, receive } = await openChat([visitor(1, 0)]);
    await receive(bot(2, 10, 'answer'));
    await receive(bot(3, 10, 'answer'));
    await receive(bot(4, 11, 'answer'));
    expect(chat.scrollTop).toBe(topOf(2) - 16);
    await receive(bot(5, 58, 'follow-up', { tall: 120 }));
    expect(chat.scrollTop).toBe(end());
  });

  it('keeps the start of a long answer in view while its cards and form arrive', async () => {
    const { chat, topOf, receive } = await openChat([visitor(1, 0)]);
    await receive(bot(2, 10, 'answer'));
    await receive(bot(3, 10, 'answer'));
    expect(chat.scrollTop).toBe(topOf(2) - 16);
    await receive(bot(4, 11, 'answer'));
    expect(chat.scrollTop).toBe(topOf(2) - 16);
  });

  it('treats what a colleague writes in one go as one reply, and later messages on their own', async () => {
    const { chat, end, topOf, receive } = await openChat([visitor(1, 0)]);
    await receive(bot(2, 30));
    await receive(bot(3, 35));
    expect(chat.scrollTop).toBe(topOf(2) - 16);
    await receive(bot(4, 90));
    expect(chat.scrollTop).toBe(end());
  });

  it('keeps the typing bubble in view, but only for a visitor at the bottom', async () => {
    const atBottom = await openChat([visitor(1, 0), bot(2, 10, 'answer')]);
    await atBottom.set({ typing: true });
    expect(atBottom.chat.scrollTop).toBe(atBottom.end());

    const long = await openChat([visitor(1, 0)]);
    await long.receive(bot(2, 10, 'answer', { tall: 390 }));
    const before = long.chat.scrollTop;
    await long.set({ typing: true });
    expect(long.chat.scrollTop).toBe(before);
    expect(before).toBeLessThanOrEqual(long.topOf(2));

    const reading = await openChat([visitor(1, 0), bot(2, 10, 'answer')]);
    reading.chat.scrollTop = 0;
    await reading.set({ typing: true });
    expect(reading.chat.scrollTop).toBe(0);
  });

  it('never pulls a visitor back who read to the end of a long answer', async () => {
    const { chat, end, receive, set } = await openChat([visitor(1, 0)]);
    await receive(bot(2, 10, 'answer'));
    await receive(bot(3, 10, 'answer'));
    chat.scrollTop = end();
    const atEnd = chat.scrollTop;
    await set({ typing: true });
    expect(chat.scrollTop).toBeGreaterThanOrEqual(atEnd);
    expect(chat.scrollTop).toBe(end());
    await receive(bot(4, 58, 'follow-up', { tall: 120 }));
    expect(chat.scrollTop).toBe(end());
  });

  it('leaves a visitor alone who scrolls through an answer while the rest of it arrives', async () => {
    const { chat, topOf, receive } = await openChat([visitor(1, 0)]);
    await receive(bot(2, 10, 'answer'));
    await receive(bot(3, 10, 'answer'));
    await receive(bot(4, 10, 'answer'));
    chat.scrollTop = topOf(3);
    await receive(bot(5, 10, 'answer'));
    expect(chat.scrollTop).toBe(topOf(3));
  });

  it('keeps a fixed message in view when its contact form follows', async () => {
    const { chat, topOf, receive } = await openChat([visitor(1, 0)]);
    await receive(bot(2, 10, undefined, { tall: 100 }));
    await receive(bot(3, 10, 'form', { tall: 390 }));
    expect(chat.scrollTop).toBeLessThanOrEqual(topOf(2));
  });

  it('shows what a colleague writes right after a long answer', async () => {
    const { chat, end, receive } = await openChat([visitor(1, 0)]);
    await receive(bot(2, 10, 'answer', { tall: 600 }));
    await receive(bot(3, 17, undefined, { tall: 80 }));
    expect(chat.scrollTop).toBe(end());
  });

  it('keeps the start of an answer in view when an out-of-office message and a form follow', async () => {
    const { chat, topOf, receive } = await openChat([visitor(1, 0)]);
    await receive(bot(2, 10, 'answer'));
    await receive(bot(3, 10, undefined, { tall: 80, message_type: 3 }));
    await receive(bot(4, 10, 'answer', { tall: 260 }));
    expect(chat.scrollTop).toBe(topOf(2) - 16);
  });

  it('stays where the visitor reads when a few older messages load, and shows their next message', async () => {
    const { chat, end, receive, set } = await openChat([
      visitor(11, 0),
      bot(12, 10, 'answer', { tall: 900 }),
    ]);
    await set({ allLoaded: false });
    chat.scrollTop = 50;
    chat.dispatchEvent(new Event('scroll'));
    await receive({ ...visitor(1, -60), tall: 200 }, { above: true });
    expect(chat.scrollTop).toBe(200);
    await receive(visitor(13, 60));
    expect(chat.scrollTop).toBe(end());
  });

  it('keeps the message a returning visitor just sent in view while older ones load', async () => {
    const { chat, end, receive, set } = await openChat([
      visitor(1, 0),
      bot(2, 10, 'answer', { tall: 90 }),
    ]);
    await set({ allLoaded: false });
    await receive({ ...visitor(3, 60), tall: 90 });
    expect(chat.scrollTop).toBe(end());
    chat.dispatchEvent(new Event('scroll'));
    await set({ fetching: true, typing: true });
    expect(chat.scrollTop).toBeGreaterThan(0);
    await set({ fetching: false, allLoaded: true });
    expect(chat.scrollTop).toBe(end());
  });
});
