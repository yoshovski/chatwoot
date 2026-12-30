<script>
import { useId } from 'vue';
import { mapGetters } from 'vuex';
import { shouldOutlineWidgetButton } from 'shared/helpers/colorHelper';

export default {
  props: {
    title: {
      type: String,
      default: '',
    },
    buttonLabel: {
      type: String,
      default: '',
    },
    language: {
      type: String,
      default: '',
    },
    items: {
      type: Array,
      default: () => [],
    },
    submittedValues: {
      type: Array,
      default: () => [],
    },
  },
  emits: ['submit', 'started'],
  setup() {
    return { formId: useId() };
  },
  data() {
    return {
      formValues: {},
      hasSubmitted: false,
    };
  },
  computed: {
    ...mapGetters({
      widgetColor: 'appConfig/getWidgetColor',
      widgetTextColor: 'appConfig/getWidgetTextColor',
    }),
    isOutlined() {
      return shouldOutlineWidgetButton(this.widgetColor);
    },
    buttonStyle() {
      if (this.isOutlined) {
        return undefined;
      }

      return {
        background: this.widgetColor,
        borderColor: this.widgetColor,
        color: this.widgetTextColor,
      };
    },
    isFormValid() {
      return this.items.reduce((acc, { name }) => {
        return !!this.formValues[name] && acc;
      }, true);
    },
  },
  mounted() {
    if (this.submittedValues.length) {
      this.updateFormValues();
    } else {
      this.setFormDefaults();
    }
  },
  methods: {
    onSubmitClick() {
      this.hasSubmitted = true;
    },
    onSubmit({ currentTarget: form }) {
      this.hasSubmitted = true;
      if (this.language && !form.checkValidity()) {
        form.querySelector(':invalid')?.focus();
        return;
      }
      if (!this.isFormValid) {
        return;
      }
      this.$emit('submit', this.formValues);
    },
    buildFormObject(formObjectArray) {
      return formObjectArray.reduce((acc, obj) => {
        return {
          ...acc,
          [obj.name]: obj.value || obj.default,
        };
      }, {});
    },
    updateFormValues() {
      this.formValues = this.buildFormObject(this.submittedValues);
    },
    setFormDefaults() {
      this.formValues = this.buildFormObject(this.items);
    },
  },
};
</script>

<template>
  <div
    :lang="language ? language.replaceAll('_', '-') : undefined"
    class="form chat-bubble agent w-full p-4 bg-n-slate-3 dark:bg-n-solid-3"
  >
    <!-- A form's content says what it is for. Without it the visitor gets bare fields, since
         nothing else in the bubble explains them. -->
    <p v-if="title" class="mb-3 mt-0 text-n-slate-12">
      {{ title }}
    </p>
    <form
      :novalidate="!!language"
      @submit.prevent="onSubmit"
      @input.once="$emit('started')"
    >
      <div
        v-for="item in items"
        :key="item.name"
        class="pb-2 w-full"
        :class="{
          'has-submitted': hasSubmitted,
        }"
      >
        <label :for="`${formId}-${item.name}`" class="text-n-slate-12">
          {{ item.label }}
        </label>
        <input
          v-if="item.type === 'email'"
          :id="`${formId}-${item.name}`"
          v-model="formValues[item.name]"
          :type="item.type"
          :pattern="item.regex"
          :title="item.title"
          :required="item.required && 'required'"
          :name="item.name"
          :placeholder="item.placeholder"
          :disabled="!!submittedValues.length"
        />
        <input
          v-else-if="['text', 'tel'].includes(item.type)"
          :id="`${formId}-${item.name}`"
          v-model="formValues[item.name]"
          :required="item.required && 'required'"
          :pattern="item.pattern"
          :title="item.title"
          :type="item.type"
          :name="item.name"
          :placeholder="item.placeholder"
          :disabled="!!submittedValues.length"
        />
        <textarea
          v-else-if="item.type === 'text_area'"
          :id="`${formId}-${item.name}`"
          v-model="formValues[item.name]"
          :required="item.required && 'required'"
          :title="item.title"
          :name="item.name"
          :placeholder="item.placeholder"
          :disabled="!!submittedValues.length"
        />
        <select
          v-else-if="item.type === 'select'"
          :id="`${formId}-${item.name}`"
          v-model="formValues[item.name]"
          :required="item.required && 'required'"
        >
          <option
            v-for="option in item.options"
            :key="option.key"
            :value="option.value"
          >
            {{ option.label }}
          </option>
        </select>
        <span class="error-message">
          {{ item.pattern_error || $t('CHAT_FORM.INVALID.FIELD') }}
        </span>
      </div>
      <button
        v-if="!submittedValues.length"
        class="button block"
        :class="{ 'is-outlined': isOutlined }"
        type="submit"
        :style="buttonStyle"
        @click="onSubmitClick"
      >
        {{ buttonLabel || $t('COMPONENTS.FORM_BUBBLE.SUBMIT') }}
      </button>
    </form>
  </div>
</template>

<style scoped lang="scss">
.form {
  label {
    @apply block font-medium py-1 px-0 capitalize;
  }

  .button {
    @apply text-sm rounded-lg;
  }

  .error-message {
    @apply text-n-ruby-9 mt-1 hidden;
  }

  input,
  textarea,
  select {
    @apply dark:bg-n-alpha-black1;
  }

  .has-submitted {
    input:invalid,
    textarea:invalid,
    select:invalid {
      @apply outline-n-ruby-8 dark:outline-n-ruby-8 hover:outline-n-ruby-9 dark:hover:outline-n-ruby-9;
    }
    input:invalid + .error-message,
    textarea:invalid + .error-message,
    select:invalid + .error-message {
      display: block;
    }
  }
}
</style>
