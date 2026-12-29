<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import { useMessageContext } from '../provider.js';
import { useInbox } from 'dashboard/composables/useInbox';
import { useAlert } from 'dashboard/composables';
import { copyTextToClipboard } from 'shared/helpers/clipboard';
import BaseBubble from './Base.vue';

const { t } = useI18n();
const { inboxId, sender, contentAttributes } = useMessageContext();

const {
  inbox,
  isAWhatsAppCloudChannel,
  isAFacebookInbox,
  isAnInstagramChannel,
  isATiktokChannel,
  isAWhatsAppChannel,
} = useInbox(inboxId.value);

const unsupportedMessage = computed(() => {
  if (isAFacebookInbox.value)
    return t('CONVERSATION.UNSUPPORTED_MESSAGE_FACEBOOK');
  if (isAnInstagramChannel.value)
    return t('CONVERSATION.UNSUPPORTED_MESSAGE_INSTAGRAM');
  if (isATiktokChannel.value)
    return t('CONVERSATION.UNSUPPORTED_MESSAGE_TIKTOK');
  return t('CONVERSATION.UNSUPPORTED_MESSAGE');
});

const whatsappError = computed(() => contentAttributes.value?.whatsappError);
const whatsappLink = computed(() => {
  const health = inbox.value?.phoneNumberHealth;
  if (
    !isAWhatsAppCloudChannel.value ||
    inbox.value?.healthCheckFailed ||
    health?.platformType !== 'CLOUD_API' ||
    health?.isOnBizApp !== true
  ) {
    return null;
  }

  const number = sender.value?.phoneNumber;
  if (sender.value?.type !== 'contact' || !/^\+[1-9]\d{1,14}$/.test(number)) {
    return null;
  }
  return `https://wa.me/${number.slice(1)}`;
});

const copyRequest = async () => {
  try {
    await copyTextToClipboard(t('CONVERSATION.WHATSAPP_UNAVAILABLE.REQUEST'));
    useAlert(t('CONVERSATION.WHATSAPP_UNAVAILABLE.COPIED'));
  } catch {
    useAlert(t('CONVERSATION.WHATSAPP_UNAVAILABLE.COPY_FAILED'));
  }
};
</script>

<template>
  <BaseBubble class="px-4 py-3 text-sm" data-bubble-name="unsupported">
    <div v-if="isAWhatsAppChannel" class="flex flex-col items-start gap-2">
      <div class="flex items-center gap-2 font-semibold">
        <span
          class="i-lucide-message-square-warning size-4 shrink-0"
          aria-hidden="true"
        />
        {{ $t('CONVERSATION.UNSUPPORTED_MESSAGE_WHATSAPP') }}
      </div>
      <p class="m-0 text-sm leading-5">
        {{ $t('CONVERSATION.WHATSAPP_UNAVAILABLE.HELP') }}
      </p>
      <div
        v-if="whatsappError"
        class="max-w-full break-words text-xs leading-5"
      >
        <span
          v-if="whatsappError.code"
          class="me-1 inline-block rounded bg-n-amber-5 px-1.5 font-medium text-n-amber-12"
        >
          {{
            $t('CONVERSATION.WHATSAPP_UNAVAILABLE.CODE', {
              code: whatsappError.code,
            })
          }}
        </span>
        {{ whatsappError.details || whatsappError.title }}
      </div>
      <button
        type="button"
        class="inline-flex items-center gap-1.5 rounded-lg border border-n-amber-7 bg-n-solid-2 px-2.5 py-1.5 text-sm font-medium text-n-slate-12 hover:bg-n-amber-2"
        @click.stop="copyRequest"
      >
        <span class="i-lucide-copy size-4" aria-hidden="true" />
        {{ $t('CONVERSATION.WHATSAPP_UNAVAILABLE.COPY') }}
      </button>
      <p v-if="whatsappLink" class="m-0 text-xs leading-5">
        {{ $t('CONVERSATION.WHATSAPP_UNAVAILABLE.ACCOUNT') }}
      </p>
      <a
        v-if="whatsappLink"
        :href="whatsappLink"
        target="_blank"
        rel="noopener noreferrer"
        class="inline-flex items-center gap-1.5 text-sm font-medium underline"
        @click.stop
      >
        <span class="i-lucide-external-link size-4" aria-hidden="true" />
        {{ $t('CONVERSATION.WHATSAPP_UNAVAILABLE.OPEN') }}
      </a>
    </div>
    <template v-else>{{ unsupportedMessage }}</template>
  </BaseBubble>
</template>
