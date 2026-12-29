<script setup>
import Icon from 'dashboard/components-next/icon/Icon.vue';

defineProps({
  plan: { type: Object, required: true },
});
</script>

<template>
  <p
    class="mb-0 inline-flex items-center gap-1.5 rounded-full bg-n-blue-3 px-3 py-1 text-xs font-medium text-n-blue-11"
  >
    <Icon icon="i-lucide-sparkles" class="size-3.5" />
    {{ $t('REGISTER.PLAN_TRIAL', { plan: plan.name, count: plan.trial_days }) }}
  </p>
</template>
