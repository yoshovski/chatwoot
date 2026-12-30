import { reactive } from 'vue';

export const attentionState = reactive({
  draft: false,
  composing: false,
  hostVisible: !document.hidden,
  hostFormActive: false,
  muted: false,
  audioReady: false,
  snoozed: false,
  previewDismissedKey: null,
});
