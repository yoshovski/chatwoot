<script setup>
import { computed } from 'vue';
import { useRoute } from 'vue-router';
import AuthLayout from '../../../components/AuthLayout/AuthLayout.vue';
import SignupForm from './components/Signup/Form.vue';
import PlanTrial from './components/PlanTrial.vue';

const route = useRoute();
// Signup grants only the active default. A pricing link cannot select another plan.
const signupPlan = computed(() => {
  const plan = window.globalConfig?.SIGNUP_PLAN;
  const requested = route.query.plan;
  if (!plan || requested === undefined) return plan;
  return typeof requested === 'string' &&
    requested.toLowerCase() === plan.name.toLowerCase()
    ? plan
    : null;
});
</script>

<template>
  <AuthLayout
    :title="signupPlan ? $t('REGISTER.TITLE') : $t('REGISTER.SUBMIT')"
    :description="$t('REGISTER.DESCRIPTION')"
    :panel-title="$t('REGISTER.PANEL.TITLE')"
    :panel-description="$t('REGISTER.PANEL.DESCRIPTION')"
  >
    <template #beforeTitle>
      <PlanTrial v-if="signupPlan" :plan="signupPlan" />
    </template>
    <SignupForm />
    <p class="mt-6 mb-0 text-sm text-n-slate-11">
      {{ $t('REGISTER.HAVE_AN_ACCOUNT') }}
      <router-link to="/app/login" class="text-link">
        {{ $t('REGISTER.LOG_IN') }}
      </router-link>
    </p>
  </AuthLayout>
</template>
