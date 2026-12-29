<script setup>
import { computed, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import AddNewRulesDialog from 'dashboard/components-next/captain/assistant/AddNewRulesDialog.vue';
import RuleCard from 'dashboard/components-next/captain/assistant/RuleCard.vue';

// One short list of plain-language rules. Adding, editing and deleting a rule saves it at once.
const props = defineProps({
  title: { type: String, required: true },
  description: { type: String, default: '' },
  items: { type: Array, default: () => [] },
  suggestions: { type: Array, default: () => [] },
  segments: { type: Array, default: () => [] },
  audiences: { type: Object, default: () => ({}) },
  placeholder: { type: String, default: '' },
  addLabel: { type: String, required: true },
});

const emit = defineEmits(['update', 'audienceChange']);
const { t } = useI18n();
const newRule = ref('');

const rows = computed(() =>
  props.items.map((content, id) => ({ id, content }))
);
const openSuggestions = computed(() =>
  props.suggestions.filter(text => !props.items.includes(text)).slice(0, 4)
);

const add = content => emit('update', [...props.items, content]);
const edit = ({ id, content }) =>
  emit(
    'update',
    props.items.map((item, index) => (index === id ? content : item))
  );
const remove = id =>
  emit(
    'update',
    props.items.filter((_, index) => index !== id)
  );
</script>

<template>
  <section class="flex flex-col gap-3">
    <div class="flex flex-wrap items-center justify-end gap-3">
      <div class="flex min-w-40 flex-1 flex-col gap-0.5">
        <h3 class="m-0 text-base font-semibold text-n-slate-12">
          {{ title }}
        </h3>
        <p v-if="description" class="m-0 text-sm text-n-slate-11">
          {{ description }}
        </p>
      </div>
      <AddNewRulesDialog
        v-model="newRule"
        :placeholder="placeholder"
        :button-label="addLabel"
        :confirm-label="
          t('CAPTAIN.ASSISTANTS.RESPONSE_GUIDELINES.ADD.NEW.CREATE')
        "
        :cancel-label="
          t('CAPTAIN.ASSISTANTS.RESPONSE_GUIDELINES.ADD.NEW.CANCEL')
        "
        @add="add"
      />
    </div>
    <div
      v-if="rows.length"
      class="divide-y divide-n-weak rounded-card border border-n-weak bg-n-solid-2 shadow-card"
    >
      <RuleCard
        v-for="row in rows"
        :id="row.id"
        :key="`${row.id}-${row.content}`"
        :content="row.content"
        @edit="edit"
        @delete="remove"
      >
        <label
          class="flex min-w-0 flex-wrap items-center gap-1.5 text-xs font-normal text-n-slate-11"
        >
          <span class="i-lucide-users size-3.5" aria-hidden="true" />
          {{ t('CAPTAIN.AGENT_UX.RULES.APPLIES_TO') }}
          <select
            :value="audiences[row.content] || ''"
            :aria-label="t('CUSTOMERS.RULE_AUDIENCE', { rule: row.content })"
            class="!m-0 !h-7 !w-auto max-w-full truncate !rounded-lg !border-0 !bg-n-slate-3 !py-0 !ps-2 !pe-7 !text-xs !font-medium !text-n-slate-12 focus-visible:!outline focus-visible:!outline-n-brand"
            @change="
              emit('audienceChange', {
                content: row.content,
                segmentId: $event.target.value,
              })
            "
          >
            <option value="">{{ t('CUSTOMERS.EVERYONE') }}</option>
            <option
              v-if="
                audiences[row.content] &&
                !segments.some(segment => segment.id === audiences[row.content])
              "
              :value="audiences[row.content]"
              disabled
            >
              {{ t('CUSTOMERS.MISSING_SEGMENT') }}
            </option>
            <option
              v-for="segment in segments"
              :key="segment.id"
              :value="segment.id"
            >
              {{ segment.name }}
            </option>
          </select>
        </label>
      </RuleCard>
    </div>
    <div
      v-if="!rows.length && openSuggestions.length"
      class="flex flex-wrap gap-2"
    >
      <button
        v-for="text in openSuggestions"
        :key="text"
        type="button"
        class="flex items-center gap-1.5 px-3 py-1.5 text-sm text-start rounded-lg outline outline-1 outline-dashed outline-n-strong text-n-slate-11 hover:text-n-slate-12 hover:bg-n-alpha-1"
        @click="add(text)"
      >
        <span class="i-lucide-plus size-3.5 shrink-0" aria-hidden="true" />
        {{ text }}
      </button>
    </div>
  </section>
</template>
