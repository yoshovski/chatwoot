import { claimProductPrompt, matchesProductPage } from '../productCampaign';
import { attentionState } from '../attentionState';

const url = 'https://store.example.test/products/pine';
const rules = { url, product_prompt: { locale: 'de', handle: 'pine' } };

describe('static product campaigns', () => {
  const state = {
    appConfig: { locale: 'de', isWidgetOpen: false },
    conversation: { conversations: {}, uiFlags: {} },
  };
  beforeEach(() => {
    vi.stubGlobal('navigator', {
      onLine: true,
      locks: { request: vi.fn((_key, _options, callback) => callback({})) },
    });
    localStorage.clear();
    window.referrerURL = url;
    attentionState.hostVisible = true;
  });
  afterEach(() => {
    delete window.referrerURL;
    localStorage.clear();
    attentionState.hostVisible = true;
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });
  it('requires the configured origin, handle, page and locale', () => {
    expect(matchesProductPage(rules, url + '?variant=1', 'de')).toBe(true);
    [
      'invalid',
      url + '-kit',
      'https://store.example.test/',
      'https://foreign.test/products/pine',
    ].forEach(page => {
      expect(matchesProductPage(rules, page, 'de')).toBe(false);
    });
    expect(matchesProductPage(rules, url, 'it')).toBe(false);
    expect(matchesProductPage({}, url, 'de')).toBe(false);
  });
  it('checks activity and visibility before reserving a shared cooldown', async () => {
    vi.useFakeTimers();
    attentionState.hostVisible = false;
    expect(await claimProductPrompt(rules, 'shop', state)).toBe(false);
    attentionState.hostVisible = true;
    expect(
      await claimProductPrompt(rules, 'shop', {
        ...state,
        conversation: { ...state.conversation, conversations: { first: {} } },
      })
    ).toBe(false);
    expect(await claimProductPrompt(rules, 'shop', state)).toBe(true);
    expect(await claimProductPrompt(rules, 'shop', state)).toBe(false);
    vi.advanceTimersByTime(86400001);
    expect(await claimProductPrompt(rules, 'shop', state)).toBe(true);
  });

  it('declines on contention, missing or denied locks and unreadable cooldowns', async () => {
    const claim = () => claimProductPrompt(rules, 'shop', state);
    navigator.locks.request.mockImplementationOnce((_key, options, done) => {
      expect(options.ifAvailable).toBe(true);
      return done(null);
    });
    expect(await claim()).toBe(false);
    navigator.locks.request.mockRejectedValueOnce(new Error('Denied'));
    expect(await claim()).toBe(false);
    localStorage.setItem('cw-product-prompt-shop', 'corrupt');
    expect(await claim()).toBe(false);
    localStorage.clear();
    navigator.locks = undefined;
    expect(await claim()).toBe(false);
    expect(localStorage.length).toBe(0);
  });

  it('rechecks route revision and attention on lock acquisition', async () => {
    const claim = () => claimProductPrompt(rules, 'shop', state, () => false);
    expect(await claim()).toBe(false);
    navigator.locks.request.mockImplementationOnce((_key, _options, done) => {
      attentionState.hostVisible = false;
      return done({});
    });
    expect(await claimProductPrompt(rules, 'shop', state)).toBe(false);
    expect(localStorage.length).toBe(0);
  });
});
