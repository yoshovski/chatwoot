import { reactive } from 'vue';
import { flushPromises } from '@vue/test-utils';
import { requestAttention } from 'widget/api/attention';
import { attentionState } from 'widget/helpers/attentionState';
import { IFrameHelper } from 'widget/helpers/utils';
import { dismissPreview, startWidgetAttention } from '../useWidgetAttention';

vi.mock('widget/api/attention', () => ({ requestAttention: vi.fn() }));
vi.mock('widget/helpers/utils', () => ({
  IFrameHelper: { isIFrame: () => true, sendMessage: vi.fn() },
}));

const showChat = ({
  nudgeReady,
  route = 'messages',
  open = true,
  status = 'pending',
  reply = {},
  others = {},
  revealing = false,
}) => {
  const seconds = Date.now() / 1000;
  const messages = reactive({
    ...others,
    1: { id: 1, message_type: 0, content: 'a tent', created_at: seconds - 2 },
    [reply.id || 2]: {
      id: 2,
      conversation_id: 7,
      message_type: 1,
      content: 'How many people is it for?',
      created_at: seconds,
      additional_attributes: {
        captain_reply_id: 'r1',
        captain_reply_final: true,
        captain_attention_intent: 'awaiting_answer',
        captain_nudge_ready: nudgeReady,
      },
      ...reply,
    },
  });
  const store = {
    dispatch: vi.fn(),
    getters: {
      'conversation/getConversation': messages,
      'conversation/getIsAgentTyping': false,
      'conversation/getIsRevealingReply': revealing,
      'conversationAttributes/getConversationParams': { status },
      'appConfig/getIsWidgetOpen': open,
    },
  };
  startWidgetAttention({
    store,
    router: { currentRoute: { value: { name: route } }, replace: vi.fn() },
  });
  return store;
};

const claims = (wanted = 'question') =>
  requestAttention.mock.calls.filter(([kind]) => kind === wanted);

describe('startWidgetAttention', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    global.IntersectionObserver = class {
      observe = vi.fn();

      disconnect = vi.fn();
    };
    requestAttention.mockReset();
    requestAttention.mockResolvedValue(null);
    IFrameHelper.sendMessage.mockReset();
    Object.assign(attentionState, {
      draft: false,
      snoozed: false,
      startedFormId: null,
      hostVisible: true,
    });
  });

  afterEach(() => vi.useRealTimers());

  describe('what counts as read', () => {
    const seen = async (options, { later = 0, meanwhile = () => {} } = {}) => {
      const onScreen = [];
      global.IntersectionObserver = vi.fn(function Observer(callback) {
        onScreen.push(() => callback([{ isIntersecting: true }]));
        return { observe: vi.fn(), disconnect: vi.fn() };
      });
      document.body.innerHTML = '<div id="cwmsg-2"></div>';
      const store = showChat(options);
      await vi.advanceTimersByTimeAsync(later);
      document.dispatchEvent(new Event('visibilitychange'));
      await flushPromises();
      onScreen.forEach(report => report());
      await vi.advanceTimersByTimeAsync(300);
      meanwhile(store.getters);
      await vi.advanceTimersByTimeAsync(300);
      return store.dispatch.mock.calls.length > 0;
    };
    const part = final => ({
      additional_attributes: {
        captain_reply_id: 'r1',
        captain_reply_final: final,
      },
    });

    it('is a reply whose last bubble is on screen', async () => {
      expect(await seen({ reply: part(true) })).toBe(true);
    });

    it('is not a reply that is still being written', async () => {
      expect(await seen({ reply: part(false) })).toBe(false);
      expect(await seen({ reply: part(true), revealing: true })).toBe(false);
    });

    it('is not a reply whose contact form is still on its way when the visitor closes the chat', async () => {
      const formArrives = getters => {
        getters['conversation/getIsRevealingReply'] = true;
      };
      const chatCloses = getters => {
        getters['appConfig/getIsWidgetOpen'] = false;
      };
      const reply = part(true);
      expect(await seen({ reply }, { meanwhile: formArrives })).toBe(false);
      expect(await seen({ reply }, { meanwhile: chatCloses })).toBe(false);
    });

    it('is a reply whose rest never came', async () => {
      expect(await seen({ reply: part(false) }, { later: 31000 })).toBe(true);
    });
  });

  it('asks for the written follow-up of an unanswered question in the open chat', async () => {
    showChat({ nudgeReady: true });
    await vi.advanceTimersByTimeAsync(19000);
    expect(claims()).toHaveLength(0);
    await vi.advanceTimersByTimeAsync(2000);
    await flushPromises();
    expect(claims()).toEqual([['question', { messageId: 2 }]]);
    expect(IFrameHelper.sendMessage).not.toHaveBeenCalled();
  });

  it('also follows up while a colleague is awaited, but not in a closed conversation', async () => {
    showChat({ nudgeReady: true, status: 'open' });
    await vi.advanceTimersByTimeAsync(21000);
    expect(claims()).toHaveLength(1);

    requestAttention.mockClear();
    showChat({ nudgeReady: true, status: 'resolved' });
    await vi.advanceTimersByTimeAsync(21000);
    expect(claims()).toHaveLength(0);
  });

  it('follows up below a contact form left empty, but never while the visitor fills it in', async () => {
    const form = {
      content: 'Please share your contact details.',
      content_type: 'form',
      additional_attributes: {
        captain_reply_final: true,
        captain_attention_intent: 'answer_complete',
      },
    };
    showChat({ status: 'open', reply: form });
    await vi.advanceTimersByTimeAsync(34000);
    expect(claims('check_in')).toHaveLength(0);
    await vi.advanceTimersByTimeAsync(2000);
    expect(claims('check_in')).toEqual([['check_in', { messageId: 2 }]]);

    requestAttention.mockClear();
    showChat({ status: 'open', reply: form });
    await vi.advanceTimersByTimeAsync(10000);
    attentionState.startedFormId = 2;
    await vi.advanceTimersByTimeAsync(120000);
    expect(claims('check_in')).toHaveLength(0);
  });

  it('waits for a form further up in the chat, until it is sent or left', async () => {
    const claimsFor = async (id, { submitted = false, startedFormId }) => {
      attentionState.startedFormId = startedFormId;
      const form = {
        id: 3,
        message_type: 1,
        content_type: 'form',
        created_at: Date.now() / 1000 - 1,
        content_attributes: submitted ? { submitted_values: [{}] } : {},
      };
      const reply = {
        id,
        content: 'The battery is covered for a year.',
        additional_attributes: {
          captain_reply_final: true,
          captain_attention_intent: 'answer_complete',
        },
      };
      showChat({ reply, others: { 3: form } });
      await vi.advanceTimersByTimeAsync(36000);
      return claims('check_in').filter(([, { messageId }]) => messageId === id);
    };
    expect(await claimsFor(5, { startedFormId: 3 })).toHaveLength(0);
    expect(
      await claimsFor(6, { startedFormId: 3, submitted: true })
    ).toHaveLength(1);
    expect(await claimsFor(7, { startedFormId: null })).toHaveLength(1);
  });

  it('leaves a waiting question alone when nothing was written for it', async () => {
    showChat({ nudgeReady: false });
    await vi.advanceTimersByTimeAsync(60000);
    expect(claims()).toHaveLength(0);
  });

  it('highlights the closed launcher for a question without a follow-up', async () => {
    requestAttention.mockImplementation(async kind =>
      kind === 'question' ? { event_id: 1 } : null
    );
    showChat({ nudgeReady: false, route: 'home', open: false });
    await vi.advanceTimersByTimeAsync(21000);
    await flushPromises();
    expect(IFrameHelper.sendMessage).toHaveBeenCalledWith({
      event: 'highlightLauncher',
    });
  });

  it('stops follow-ups for the visit once the visitor closes one', () => {
    dismissPreview('7:r1');
    expect(attentionState.snoozed).toBe(false);
    dismissPreview('7:r2', { snooze: true });
    expect(attentionState.snoozed).toBe(true);
    expect(requestAttention).toHaveBeenCalledWith('snooze');
  });
});
