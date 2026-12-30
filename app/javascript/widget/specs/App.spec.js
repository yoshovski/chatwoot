import App from '../App.vue';
import ConversationWrap from '../components/ConversationWrap.vue';
import { IFrameHelper } from '../helpers/utils';

vi.mock('widget/helpers/utils', async importOriginal => ({
  ...(await importOriginal()),
  IFrameHelper: { sendMessage: vi.fn(), isIFrame: () => true },
}));

describe('opening the chat from the closed-chat card', () => {
  const open = isWidgetOpen => {
    const dispatch = vi.fn();
    App.methods.openFromPreviewCard.call({
      isIFrame: true,
      isWidgetOpen,
      $store: { dispatch },
      unsetUnreadView: vi.fn(),
    });
    return dispatch;
  };

  beforeEach(() => IFrameHelper.sendMessage.mockClear());

  it('uses an event that page scripts from before this version know', () => {
    expect(open(false)).toHaveBeenCalledWith(
      'appConfig/toggleWidgetOpen',
      true
    );
    expect(IFrameHelper.sendMessage).toHaveBeenCalledWith({
      event: 'toggleBubble',
    });
  });

  it('does not close a chat that is open already', () => {
    open(true);
    expect(IFrameHelper.sendMessage).not.toHaveBeenCalled();
  });
});

describe('the opening line of an empty chat', () => {
  const { isEmpty } = ConversationWrap.computed;
  const chat = overrides => ({
    conversationSize: 0,
    isFetchingList: false,
    isCreating: false,
    $store: { state: { campaign: { campaignHasExecuted: false } } },
    ...overrides,
  });

  it('shows only while nothing is there and nothing is on its way', () => {
    expect(isEmpty.call(chat())).toBe(true);
    expect(isEmpty.call(chat({ conversationSize: 1 }))).toBe(false);
    expect(isEmpty.call(chat({ isFetchingList: true }))).toBe(false);
    expect(isEmpty.call(chat({ isCreating: true }))).toBe(false);
    expect(
      isEmpty.call(
        chat({ $store: { state: { campaign: { campaignHasExecuted: true } } } })
      )
    ).toBe(false);
  });
});
