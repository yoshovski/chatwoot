import { nextTick, watch } from 'vue';
import { emitter } from 'shared/helpers/mitt';
import { ON_AGENT_MESSAGE_RECEIVED } from 'widget/constants/widgetBusEvents';
import { IFrameHelper } from 'widget/helpers/utils';
import { MESSAGE_TYPE } from 'widget/helpers/constants';
import { requestAttention } from 'widget/api/attention';
import { attentionState } from 'widget/helpers/attentionState';
import {
  attentionCandidate,
  createAttentionTimer,
  publicMessages,
  replyKey,
} from 'widget/helpers/attentionPolicy';

// The server only needs to know the visit is alive, not every keystroke.
const ACTIVITY_INTERVAL_MS = 30000;
// The bubbles of one reply are created together; after this long the rest of it is not coming anymore.
const REST_OF_REPLY_SECONDS = 30;
// A contact form is a message of its own that arrives right after the reply it belongs to.
const READ_AFTER_MS = 500;
const ACTIVITY_EVENTS = ['pointerdown', 'keydown', 'input', 'scroll'];
const storageKey = () =>
  `cw-attention:${window.chatwootWebChannel?.websiteToken}:dismissed`;

const acknowledge = (kind, grant) =>
  requestAttention(kind, { eventId: grant.event_id }).catch(() => {});

// Closing a reply preview only keeps that reply from coming back. Closing a follow-up stops them for this visit.
export const dismissPreview = (key, { snooze = false } = {}) => {
  if (snooze) {
    attentionState.snoozed = true;
    requestAttention('snooze').catch(() => {});
  }
  attentionState.previewDismissedKey = key;
  try {
    localStorage.setItem(storageKey(), key);
  } catch {
    // Embedded storage can be unavailable; the preview is then dismissed for this page view.
  }
};

export const startWidgetAttention = ({ store, router }) => {
  let lastActivity = 0;
  let seenObserver;
  let seenTimer;
  const soundedReplies = new Set();
  try {
    attentionState.previewDismissedKey = localStorage.getItem(storageKey());
  } catch {
    // Optional local cache.
  }

  const messages = () => store.getters['conversation/getConversation'];
  const route = () => router.currentRoute.value.name;
  const isWidgetOpen = () =>
    store.getters['appConfig/getIsWidgetOpen'] || !IFrameHelper.isIFrame();
  const isOpen = () => isWidgetOpen() && route() === 'messages';
  // The closed-chat preview counts as closed: the chat itself is not on screen.
  const isPreviewCard = () => route() === 'unread-messages';
  const isVisible = () => !document.hidden && attentionState.hostVisible;
  // However long they look for a detail, and also when the form is further up in the chat.
  const isFillingInForm = () => {
    const form = messages()[attentionState.startedFormId];
    return !!form && !form.content_attributes?.submitted_values?.length;
  };
  const isBlocked = () =>
    !isVisible() ||
    !navigator.onLine ||
    attentionState.draft ||
    attentionState.composing ||
    isFillingInForm() ||
    attentionState.hostFormActive ||
    attentionState.snoozed ||
    store.getters['conversation/getIsAgentTyping'] ||
    // An open chat can still wait for a colleague; the server knows who answers it.
    !['pending', 'open'].includes(
      store.getters['conversationAttributes/getConversationParams'].status
    ) ||
    (isWidgetOpen() && !isOpen() && !isPreviewCard());

  const timer = createAttentionTimer({
    claim: candidate =>
      requestAttention(candidate.kind, { messageId: candidate.messageId }),
    discard: grant => acknowledge('expired', grant),
    // A written follow-up arrives as a message; what is left to show here is the launcher's highlight.
    present: (candidate, grant) => {
      IFrameHelper.sendMessage({ event: 'highlightLauncher' });
      acknowledge('presented', grant);
    },
  });

  const activity = () => {
    timer.activity();
    if (!isVisible() || Date.now() - lastActivity < ACTIVITY_INTERVAL_MS) {
      return;
    }
    lastActivity = Date.now();
    requestAttention('activity').catch(() => {});
  };

  const isMoreComing = () => {
    const last = publicMessages(messages()).at(-1);
    return (
      store.getters['conversation/getIsRevealingReply'] ||
      (last?.additional_attributes?.captain_reply_final === false &&
        Date.now() / 1000 - last.created_at < REST_OF_REPLY_SECONDS)
    );
  };

  // A reply is read when its last bubble is actually on screen, not when the route opens. Whoever closes the chat before
  // that gets the badge, also on the next page.
  const observeSeen = async () => {
    seenObserver?.disconnect();
    clearTimeout(seenTimer);
    if (!isOpen() || !isVisible() || isMoreComing()) return;
    await nextTick();
    const last = publicMessages(messages()).at(-1);
    const element = last && document.getElementById(`cwmsg-${last.id}`);
    if (!element || !isOpen() || !isVisible() || isMoreComing()) return;
    seenObserver = new IntersectionObserver(
      entries => {
        if (!entries.some(entry => entry.isIntersecting)) return;
        seenObserver.disconnect();
        clearTimeout(seenTimer);
        seenTimer = setTimeout(() => {
          if (isOpen() && isVisible() && !isMoreComing())
            store.dispatch('conversation/setUserLastSeen');
        }, READ_AFTER_MS);
      },
      { root: document.querySelector('.conversation--container') }
    );
    seenObserver.observe(element);
  };

  const refresh = () => {
    let candidate = attentionCandidate(messages());
    // A waiting question without a written follow-up only nudges the closed launcher: the preview card
    // already shows it and the open chat has it on screen.
    if (
      candidate?.kind === 'question' &&
      !candidate.hasNudge &&
      (isPreviewCard() || isOpen())
    )
      candidate = null;
    const latest = publicMessages(messages()).at(-1);
    const dismissed =
      latest && attentionState.previewDismissedKey === replyKey(latest);
    timer.update(candidate, isBlocked() || dismissed);
    observeSeen();
  };

  // One sound per logical reply, only when the chat is not in front of the visitor. The server
  // grants it to one tab; a sound that can't play now is dropped, never replayed later.
  const canSound = () =>
    !(isOpen() && isVisible()) &&
    !attentionState.muted &&
    attentionState.audioReady;
  const onMessage = async message => {
    if (message?.message_type !== MESSAGE_TYPE.OUTGOING) return;
    if (message.additional_attributes?.captain_initiated || message.campaign_id)
      return;
    const key = replyKey(message);
    if (soundedReplies.has(key)) return;
    soundedReplies.add(key);
    if (!canSound()) return;
    try {
      const grant = await requestAttention('sound', { messageId: message.id });
      if (!grant) return;
      if (!canSound()) {
        acknowledge('expired', grant);
        return;
      }
      IFrameHelper.sendMessage({ event: 'playAudio', replyKey: key });
      acknowledge('presented', grant);
    } catch {
      // A missed sound stays missed.
    }
  };

  const onHostEvent = event => {
    if (!IFrameHelper.isAValidEvent(event)) return;
    const data = IFrameHelper.getMessage(event);
    if (data.event !== 'attention-host-state') return;
    attentionState.hostVisible = data.visible;
    attentionState.hostFormActive = data.formActive;
    attentionState.muted = data.muted;
    attentionState.audioReady = data.audioReady;
  };
  const onVisibility = () => {
    activity();
    refresh();
  };

  watch(
    () => [
      messages(),
      store.getters['conversation/getIsAgentTyping'],
      store.getters['conversationAttributes/getConversationParams'].status,
      store.getters['appConfig/getIsWidgetOpen'],
      route(),
      attentionState.draft,
      attentionState.composing,
      isFillingInForm(),
      attentionState.hostVisible,
      attentionState.hostFormActive,
      attentionState.snoozed,
    ],
    refresh,
    { deep: true }
  );
  ACTIVITY_EVENTS.forEach(event =>
    document.addEventListener(event, activity, { passive: true, capture: true })
  );
  window.addEventListener('message', onHostEvent);
  window.addEventListener('online', onVisibility);
  window.addEventListener('offline', onVisibility);
  document.addEventListener('visibilitychange', onVisibility);
  emitter.on(ON_AGENT_MESSAGE_RECEIVED, onMessage);
  activity();
  refresh();
};
