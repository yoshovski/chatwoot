<script setup>
import { computed, ref, nextTick, onMounted } from 'vue';
import ChatCard from 'shared/components/ChatCard.vue';

const props = defineProps({
  items: {
    type: Array,
    default: () => [],
  },
});

const CARD_GAP = 12;
// Half of a card's photo: the arrows never cover the text.
const ARROW_TOP = '5.625rem';

const rail = ref(null);
const atStart = ref(true);
const atEnd = ref(true);

const arrowTop = computed(() =>
  props.items.some(item => item.media_url) ? ARROW_TOP : '50%'
);

const syncEdges = () => {
  const el = rail.value;
  if (!el) return;

  // A pixel of slack: fractional widths otherwise leave an arrow showing with nowhere to go.
  atStart.value = el.scrollLeft <= 1;
  atEnd.value = el.scrollLeft + el.clientWidth >= el.scrollWidth - 1;
};

const scrollCards = direction => {
  const el = rail.value;
  if (!el) return;

  const card = el.firstElementChild;
  const step = card ? card.offsetWidth + CARD_GAP : el.clientWidth;
  el.scrollBy({ left: direction * step, behavior: 'smooth' });
};

onMounted(() => nextTick(syncEdges));
</script>

<template>
  <div class="relative">
    <div
      ref="rail"
      class="card-rail flex items-stretch gap-3 overflow-x-auto snap-x snap-mandatory pb-1"
      @scroll.passive="syncEdges"
    >
      <ChatCard
        v-for="item in items"
        :key="item.title"
        :media-url="item.media_url"
        :title="item.title"
        :description="item.description"
        :actions="item.actions"
      />
    </div>
    <button
      v-if="!atStart"
      type="button"
      class="card-nav ltr:left-2 rtl:right-2"
      :style="{ top: arrowTop }"
      :aria-label="$t('COMPONENTS.CARD_CAROUSEL.PREVIOUS')"
      @click="scrollCards(-1)"
    >
      <i class="i-lucide-chevron-left size-4" />
    </button>
    <button
      v-if="!atEnd"
      type="button"
      class="card-nav ltr:right-2 rtl:left-2"
      :style="{ top: arrowTop }"
      :aria-label="$t('COMPONENTS.CARD_CAROUSEL.NEXT')"
      @click="scrollCards(1)"
    >
      <i class="i-lucide-chevron-right size-4" />
    </button>
  </div>
</template>

<style scoped lang="scss">
.card-rail {
  // The arrows are the affordance here, so the native bar only adds noise inside a bubble.
  scrollbar-width: none;

  &::-webkit-scrollbar {
    display: none;
  }
}

.card-nav {
  @apply absolute z-10 grid -translate-y-1/2 place-items-center size-7 rounded-full border border-solid border-n-weak bg-n-background text-n-slate-12 shadow-md cursor-pointer transition-colors;

  &:hover {
    @apply bg-n-slate-3 border-n-slate-8;
  }
}
</style>
