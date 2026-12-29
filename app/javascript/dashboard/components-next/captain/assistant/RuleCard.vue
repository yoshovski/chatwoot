<script setup>
import { computed, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import Button from 'dashboard/components-next/button/Button.vue';
import Checkbox from 'dashboard/components-next/checkbox/Checkbox.vue';
import InlineInput from 'dashboard/components-next/inline-input/InlineInput.vue';

const props = defineProps({
  id: {
    type: Number,
    required: true,
  },
  content: {
    type: String,
    required: true,
  },
  selectable: {
    type: Boolean,
    default: false,
  },
  isSelected: {
    type: Boolean,
    default: false,
  },
});
const emit = defineEmits(['select', 'hover', 'edit', 'delete']);
const { t } = useI18n();
const modelValue = computed({
  get: () => props.isSelected,
  set: () => emit('select', props.id),
});

const isEditing = ref(false);
const editedContent = ref(props.content);

const startEdit = () => {
  isEditing.value = true;
  editedContent.value = props.content;
};

const saveEdit = () => {
  const content = editedContent.value.trim();
  if (!content) return;
  isEditing.value = false;
  if (content === props.content) return;
  emit('edit', { id: props.id, content });
};
</script>

<template>
  <div
    class="flex min-w-0 items-start gap-3 px-4 py-3"
    @mouseenter="emit('hover', true)"
    @mouseleave="emit('hover', false)"
  >
    <Checkbox v-if="selectable" v-model="modelValue" />
    <div class="flex min-w-0 flex-1 flex-col gap-2">
      <InlineInput
        v-if="isEditing"
        v-model="editedContent"
        focus-on-mount
        @enter-press="saveEdit"
        @escape-press="isEditing = false"
      />
      <p v-else class="m-0 break-words text-sm leading-5 text-n-slate-12">
        {{ content }}
      </p>
      <slot />
    </div>
    <div class="flex shrink-0 items-center gap-1">
      <Button
        v-if="isEditing"
        icon="i-lucide-check"
        :aria-label="t('CAPTAIN.AGENT_UX.RULES.SAVE')"
        :disabled="!editedContent.trim()"
        sm
        ghost
        @click="saveEdit"
      />
      <Button
        v-else
        icon="i-lucide-pen"
        :aria-label="t('CAPTAIN.AGENT_UX.RULES.EDIT')"
        slate
        sm
        ghost
        @click="startEdit"
      />
      <Button
        v-if="isEditing"
        icon="i-lucide-x"
        :aria-label="t('CAPTAIN.AGENT_UX.RULES.CANCEL')"
        slate
        sm
        ghost
        @click="isEditing = false"
      />
      <Button
        v-else
        icon="i-lucide-trash"
        :aria-label="t('CAPTAIN.AGENT_UX.RULES.DELETE')"
        slate
        sm
        ghost
        @click="emit('delete', id)"
      />
    </div>
  </div>
</template>
