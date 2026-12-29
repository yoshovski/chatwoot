<script setup>
// Translation keys are selected from the fixed mappings in this screen.
/* eslint-disable @intlify/vue-i18n/no-dynamic-keys */
import { computed, ref, onMounted } from 'vue';
import { useI18n } from 'vue-i18n';
import ContactsAPI from 'dashboard/api/contacts';
import { useAssistantSettings } from '../settings/useAssistantSettings';
import { useBusinessExamples } from 'dashboard/components-next/captain/assistant/useBusinessExamples';

import SettingsPageLayout from 'dashboard/components-next/captain/pageComponents/assistant/settings/SettingsPageLayout.vue';
import SettingsSplit from 'dashboard/components-next/captain/pageComponents/assistant/settings/SettingsSplit.vue';
import SettingsCard from 'dashboard/components-next/captain/pageComponents/assistant/settings/SettingsCard.vue';
import SettingsPanel from 'dashboard/components-next/captain/pageComponents/assistant/settings/SettingsPanel.vue';
import SummaryRow from 'dashboard/components-next/captain/pageComponents/assistant/settings/SummaryRow.vue';
import RuleList from 'dashboard/components-next/captain/pageComponents/assistant/settings/RuleList.vue';
import AssistantWidgetTest from 'next/captain/assistant/AssistantWidgetTest.vue';
import AssistantOffLimitsMessage from 'dashboard/components-next/captain/pageComponents/assistant/settings/AssistantOffLimitsMessage.vue';
import AssistantLimits from 'dashboard/components-next/captain/pageComponents/assistant/settings/AssistantLimits.vue';

// Everything that tells the agent what to do, what to avoid and what it can't do, in one place.
// Was split across Instructions (style rules) and Boundaries.
const { t } = useI18n();
const { assistantId, assistant, updateAssistant } = useAssistantSettings();
const examples = useBusinessExamples(assistantId);
const U = 'CAPTAIN.AGENT_UX.RULES';

const name = computed(() => assistant.value?.name || '');
const guidelines = computed(() => assistant.value?.response_guidelines || []);
const guardrails = computed(() => assistant.value?.guardrails || []);

const category = ref('guidelines');
const groups = computed(() => [
  {
    key: 'guidelines',
    label: t(`${U}.GUIDELINES`),
    count: guidelines.value.length,
  },
  { key: 'topics', label: t(`${U}.TOPICS`), count: guardrails.value.length },
  {
    key: 'limits',
    label: t(`${U}.LIMITS`),
    count: assistant.value?.config?.limits?.length || 0,
  },
]);

const segments = ref([]);
const segmentNames = {
  all: 'CUSTOMERS.SEGMENTS.ALL',
  online: 'CUSTOMERS.SEGMENTS.ONLINE',
  leads: 'CUSTOMERS.SEGMENTS.LEADS',
  new: 'CUSTOMERS.SEGMENTS.NEW',
  waiting: 'CUSTOMERS.SEGMENTS.WAITING',
};
onMounted(async () => {
  try {
    segments.value = (await ContactsAPI.segments()).data.payload.map(
      segment => ({
        ...segment,
        name: segment.built_in ? t(segmentNames[segment.id]) : segment.name,
      })
    );
  } catch {
    /* Existing rules remain editable when the segment list is unavailable. */
  }
});
const ruleAudiences = computed(
  () => assistant.value?.config?.rule_segments || {}
);
const saveRules = (field, list) => {
  const previous = assistant.value[field] || [];
  const audiences = ruleAudiences.value[field] || {};
  const next = Object.fromEntries(
    list
      .map((text, index) => [
        text,
        audiences[text] ||
          (previous.length === list.length ? audiences[previous[index]] : ''),
      ])
      .filter(([, segment]) => segment)
  );
  return updateAssistant({
    [field]: list,
    config: {
      ...assistant.value.config,
      rule_segments: { ...ruleAudiences.value, [field]: next },
    },
  });
};
const saveAudience = (field, { content, segmentId }) => {
  const next = { ...ruleAudiences.value[field] };
  if (segmentId) next[content] = segmentId;
  else delete next[content];
  return updateAssistant({
    config: {
      ...assistant.value.config,
      rule_segments: { ...ruleAudiences.value, [field]: next },
    },
  });
};
const saveGuidelines = list => saveRules('response_guidelines', list);
const saveGuardrails = list => saveRules('guardrails', list);

const declineOpen = ref(false);
const offLimitsDraft = ref('');
const declineSummary = computed(
  () => assistant.value?.config?.off_limits_message || t(`${U}.DEFAULT_DECLINE`)
);
const example = computed(() => [
  {
    role: 'user',
    content:
      category.value === 'topics'
        ? examples.offLimitsQuestion.value
        : examples.question.value,
  },
  {
    role: 'assistant',
    content:
      category.value === 'topics'
        ? offLimitsDraft.value.trim() ||
          assistant.value?.config?.off_limits_message ||
          t('CAPTAIN.ASSISTANTS.SETTINGS.BOUNDARIES.OFF_LIMITS.PLACEHOLDER')
        : examples.reply(assistant.value?.config?.tone),
  },
]);
</script>

<template>
  <SettingsPageLayout :heading="t('CAPTAIN.AGENT_UX.SECTIONS.BEHAVIOR')">
    <SettingsSplit
      class="!gap-4 xl:!grid-cols-[minmax(0,1fr)_minmax(20rem,32%)] [&>.settings-sections]:!gap-4"
    >
      <div
        class="flex flex-wrap gap-1 rounded-xl border border-n-weak bg-n-solid-2 p-1"
      >
        <button
          v-for="group in groups"
          :key="group.key"
          type="button"
          :aria-pressed="category === group.key"
          class="flex flex-1 items-center justify-center gap-1.5 whitespace-nowrap rounded-lg px-1.5 py-2 text-xs font-medium sm:px-3 sm:text-sm"
          :class="
            category === group.key
              ? 'bg-n-blue-3 text-n-blue-11'
              : 'text-n-slate-11 hover:bg-n-alpha-2'
          "
          @click="category = group.key"
        >
          {{ group.label }}
          <span class="rounded-md bg-n-alpha-2 px-1.5 text-xs tabular-nums">{{
            group.count
          }}</span>
        </button>
      </div>
      <RuleList
        v-show="category === 'guidelines'"
        :title="t(`${U}.ALWAYS_TITLE`)"
        :description="t(`${U}.ALWAYS_DESC`, { name })"
        :items="guidelines"
        :segments="segments"
        :audiences="ruleAudiences.response_guidelines"
        :suggestions="examples.guidelines.value"
        :placeholder="
          t('CAPTAIN.ASSISTANTS.RESPONSE_GUIDELINES.ADD.NEW.PLACEHOLDER')
        "
        :add-label="t('CAPTAIN.AGENT_UX.RULES.ADD_RULE')"
        @audience-change="saveAudience('response_guidelines', $event)"
        @update="saveGuidelines"
      />

      <div v-show="category === 'topics'" class="flex flex-col gap-3">
        <RuleList
          :title="t(`${U}.NEVER_TITLE`)"
          :description="t(`${U}.NEVER_DESC`, { name })"
          :items="guardrails"
          :segments="segments"
          :audiences="ruleAudiences.guardrails"
          :suggestions="examples.guardrails.value"
          :placeholder="t('CAPTAIN.ASSISTANTS.GUARDRAILS.ADD.NEW.PLACEHOLDER')"
          :add-label="t('CAPTAIN.AGENT_UX.RULES.ADD_RULE')"
          @audience-change="saveAudience('guardrails', $event)"
          @update="saveGuardrails"
        />
        <SettingsCard>
          <SummaryRow
            icon="i-lucide-message-square-x"
            :title="t(`${U}.DECLINE_TITLE`, { name })"
            :summary="declineSummary"
            @edit="declineOpen = true"
          />
        </SettingsCard>
      </div>

      <section v-show="category === 'limits'" class="flex flex-col gap-3">
        <div class="flex flex-col gap-0.5">
          <h3 class="m-0 text-base font-semibold text-n-slate-12">
            {{ t(`${U}.CANT_TITLE`) }}
          </h3>
          <p class="m-0 text-sm text-n-slate-11">
            {{ t(`${U}.CANT_DESC`, { name }) }}
          </p>
        </div>
        <AssistantLimits :assistant="assistant" @submit="updateAssistant" />
      </section>

      <template #preview>
        <AssistantWidgetTest
          :key="assistantId"
          :assistant-id="assistantId"
          :example="example"
        />
      </template>
    </SettingsSplit>

    <SettingsPanel
      v-model:open="declineOpen"
      :title="t(`${U}.DECLINE_TITLE`, { name })"
      :description="t(`${U}.DECLINE_PANEL_DESC`)"
    >
      <AssistantOffLimitsMessage
        v-model:draft="offLimitsDraft"
        :assistant="assistant"
        @submit="updateAssistant"
      />
    </SettingsPanel>
  </SettingsPageLayout>
</template>
