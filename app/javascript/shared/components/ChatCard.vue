<script setup>
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import CardButton from 'shared/components/CardButton.vue';
import { splitPrice } from 'shared/helpers/cardPrice';

const props = defineProps({
  title: { type: String, default: '' },
  description: { type: String, default: '' },
  mediaUrl: { type: String, default: '' },
  actions: { type: Array, default: () => [] },
});

const { locale } = useI18n();
const details = computed(() => splitPrice(props.description, locale.value));
</script>

<!-- Not a .chat-bubble: that class sets display and padding of its own, and the footers would no longer line up. -->
<template>
  <article
    class="chat-card flex w-60 shrink-0 snap-start flex-col overflow-hidden rounded-2xl border border-solid border-n-weak bg-n-background text-start dark:bg-n-solid-2"
  >
    <img
      v-if="mediaUrl"
      class="aspect-[4/3] w-full shrink-0 bg-white object-cover"
      :src="mediaUrl"
      :alt="title"
      loading="lazy"
    />
    <div class="flex flex-1 flex-col p-3">
      <h4
        class="!m-0 line-clamp-2 break-words !text-sm !font-medium !leading-5 text-n-slate-12"
        :title="title"
      >
        {{ title }}
      </h4>
      <p
        v-if="details.text"
        class="!mb-0 !mt-1 line-clamp-3 whitespace-pre-line break-words text-xs leading-[1.125rem] text-n-slate-11"
      >
        {{ details.text }}
      </p>
      <!-- Pinned to the bottom, so price and button line up across cards of unequal text length. -->
      <div class="mt-auto pt-3" data-testid="card-footer">
        <p
          v-if="details.price"
          class="!mb-1 !mt-0 text-base font-semibold leading-6 tabular-nums text-n-slate-12"
        >
          {{ details.price }}
        </p>
        <CardButton
          v-for="action in actions"
          :key="action.id"
          :action="action"
        />
      </div>
    </div>
  </article>
</template>
