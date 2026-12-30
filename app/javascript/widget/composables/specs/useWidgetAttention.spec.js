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
}) => {
  const seconds = Date.now() / 1000;
  const messages = reactive({
    1: { id: 1, message_type: 0, content: 'a tent', created_at: seconds - 2 },
    2: {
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
    },
  });
  startWidgetAttention({
    store: {
      dispatch: vi.fn(),
      getters: {
        'conversation/getConversation': messages,
        'conversation/getIsAgentTyping': false,
        'conversationAttributes/getConversationParams': { status },
        'appConfig/getIsWidgetOpen': open,
      },
    },
    router: { currentRoute: { value: { name: route } }, replace: vi.fn() },
  });
};

const claims = () =>
  requestAttention.mock.calls.filter(([kind]) => kind === 'question');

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
      hostVisible: true,
    });
  });

  afterEach(() => vi.useRealTimers());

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
