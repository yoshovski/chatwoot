import { attentionState } from './attentionState';

// Product prompts are scoped by the server to a connected storefront and
// one merchant-selected handle. Page data can disqualify a prompt, never create it.
export const matchesProductPage = (rules, page, locale) => {
  const target = rules?.product_prompt;
  if (!target?.handle || !target.locale || target.locale !== locale)
    return false;
  try {
    const current = new URL(page);
    const approved = new URL(rules.url);
    return (
      current.protocol === 'https:' &&
      current.origin === approved.origin &&
      !current.username &&
      !current.password &&
      approved.pathname === '/products/' + target.handle &&
      current.pathname === approved.pathname
    );
  } catch {
    return false;
  }
};

const eligible = (rules, rootState) => {
  const { conversation, appConfig } = rootState;
  if (
    !matchesProductPage(rules, window.referrerURL, appConfig.locale) ||
    !conversation ||
    Object.keys(conversation.conversations).length ||
    conversation.uiFlags.isFetchingList ||
    conversation.uiFlags.isAgentTyping ||
    appConfig.isWidgetOpen ||
    !attentionState.hostVisible ||
    document.hidden ||
    !navigator.onLine ||
    attentionState.hostFormActive ||
    attentionState.offer ||
    attentionState.snoozed ||
    attentionState.draft ||
    attentionState.composing
  ) {
    return false;
  }

  return true;
};

// localStorage alone cannot make a read followed by a write atomic across tabs.
// Fail closed when this browser or embedded origin denies locks or storage.
export const claimProductPrompt = async (
  rules,
  token,
  rootState,
  isCurrent = () => true
) => {
  if (!token || !eligible(rules, rootState)) return false;
  const key = 'cw-product-prompt-' + token;
  try {
    if (!navigator.locks?.request) return false;
    return await navigator.locks.request(key, { ifAvailable: true }, lock => {
      if (!lock || !isCurrent() || !eligible(rules, rootState)) return false;
      const expires = Number(localStorage.getItem(key));
      const now = Date.now();
      if (!Number.isSafeInteger(expires) || expires > now) return false;
      localStorage.setItem(key, String(now + 86400000));
      return true;
    });
  } catch {
    return false;
  }
};
