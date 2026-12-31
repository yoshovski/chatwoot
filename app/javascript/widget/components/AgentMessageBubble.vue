<script>
import { useMessageFormatter } from 'shared/composables/useMessageFormatter';
import ChatCards from 'shared/components/ChatCards.vue';
import ChatForm from 'shared/components/ChatForm.vue';
import ChatOptions from 'shared/components/ChatOptions.vue';
import ChatArticle from './template/Article.vue';
import EmailInput from './template/EmailInput.vue';
import CustomerSatisfaction from 'shared/components/CustomerSatisfaction.vue';
import IntegrationCard from './template/IntegrationCard.vue';
import MessageSources from 'shared/components/MessageSources.vue';
import MessageVideo from 'shared/components/MessageVideo.vue';
import { extractVideo } from 'shared/helpers/videoLinks';
import { extractScreenshots } from 'shared/helpers/screenshotLinks';
import { attentionState } from 'widget/helpers/attentionState';
import MessageScreenshots from 'shared/components/MessageScreenshots.vue';

export default {
  name: 'AgentMessageBubble',
  components: {
    ChatArticle,
    ChatCards,
    ChatForm,
    ChatOptions,
    EmailInput,
    CustomerSatisfaction,
    IntegrationCard,
    MessageSources,
    MessageVideo,
    MessageScreenshots,
  },
  props: {
    message: { type: String, default: null },
    contentType: { type: String, default: null },
    messageType: { type: Number, default: null },
    messageId: { type: Number, default: null },
    messageContentAttributes: {
      type: Object,
      default: () => {},
    },
    agentName: { type: String, default: '' },
    showAgentName: { type: Boolean, default: false },
    hideOptions: { type: Boolean, default: false },
  },
  setup() {
    const { formatMessage, getPlainText, truncateMessage, highlightContent } =
      useMessageFormatter();
    return {
      formatMessage,
      getPlainText,
      truncateMessage,
      highlightContent,
    };
  },
  data() {
    return { isFormStarted: false };
  },
  computed: {
    isTemplate() {
      return this.messageType === 3;
    },
    isTemplateEmail() {
      return this.contentType === 'input_email';
    },
    isCards() {
      return this.contentType === 'cards';
    },
    isOptions() {
      return this.contentType === 'input_select';
    },
    isForm() {
      return this.contentType === 'form';
    },
    // An ignored contact form can come back later in the chat, and only the newest one stays open. A form the visitor is
    // filling in stays too, and so does one with another purpose: a lead form saves more than an address.
    isReplacedForm() {
      const { type, purpose } = this.messageContentAttributes || {};
      if (type !== 'contact_capture' || this.isFormStarted) return false;
      const messages =
        this.$store.getters['conversation/getConversation'] || {};
      return Object.values(messages).some(
        ({ id, content_attributes: attributes }) =>
          id > this.messageId &&
          attributes?.type === type &&
          attributes.purpose === purpose
      );
    },
    isArticle() {
      return this.contentType === 'article';
    },
    isCSAT() {
      return this.contentType === 'input_csat';
    },
    // Pages an AI agent answer relied on, shown at the foot of its bubble.
    sources() {
      return this.messageContentAttributes?.captain_sources || [];
    },
    // A video link on its own line plays as a card under the text instead.
    videoContent() {
      return extractVideo(this.screenshotContent.text);
    },
    screenshotContent() {
      return extractScreenshots(this.message);
    },
    isIntegrations() {
      return this.contentType === 'integrations';
    },
  },
  methods: {
    onFormStarted() {
      this.isFormStarted = true;
      attentionState.startedFormId = this.messageId;
    },
    onResponse(messageResponse) {
      this.$store.dispatch('message/update', messageResponse);
    },
    onOptionSelect(selectedOption) {
      this.onResponse({
        submittedValues: [selectedOption],
        messageId: this.messageId,
      });
    },
    onFormSubmit(formValues) {
      const formValuesAsArray = Object.keys(formValues).map(key => ({
        name: key,
        value: formValues[key],
      }));
      this.onResponse({
        submittedValues: formValuesAsArray,
        messageId: this.messageId,
      });
    },
  },
};
</script>

<template>
  <div class="chat-bubble-wrap">
    <div
      v-if="
        !isCards && !isOptions && !isForm && !isArticle && !isCards && !isCSAT
      "
      class="chat-bubble agent bg-n-slate-3 dark:bg-n-solid-3 text-n-slate-12"
    >
      <div
        v-dompurify-html="formatMessage(videoContent.text, false)"
        class="message-content text-n-slate-12 [&>ul:not(:last-child)]:mb-4 [&>ol:not(:last-child)]:mb-4"
      />
      <MessageVideo
        v-if="videoContent.video"
        :video="videoContent.video"
        :play-label="$t('MESSAGE_VIDEO.PLAY')"
      />
      <MessageScreenshots :screenshots="screenshotContent.screenshots" />
      <MessageSources :sources="sources" :label="$t('MESSAGE_SOURCES.LABEL')" />
      <EmailInput
        v-if="isTemplateEmail"
        :message-id="messageId"
        :message-content-attributes="messageContentAttributes"
      />

      <IntegrationCard
        v-if="isIntegrations"
        :message-id="messageId"
        :meeting-data="messageContentAttributes.data"
      />
    </div>
    <div v-if="isOptions">
      <ChatOptions
        :title="videoContent.text"
        :options="messageContentAttributes.items"
        :hide-fields="hideOptions"
        :disabled="hideOptions"
        :agent-name="agentName"
        :show-agent-name="showAgentName"
        @option-select="onOptionSelect"
      >
        <MessageVideo
          v-if="videoContent.video"
          :video="videoContent.video"
          :play-label="$t('MESSAGE_VIDEO.PLAY')"
        />
        <MessageScreenshots :screenshots="screenshotContent.screenshots" />
        <MessageSources
          :sources="sources"
          :label="$t('MESSAGE_SOURCES.LABEL')"
        />
      </ChatOptions>
    </div>
    <div
      v-if="isForm && isReplacedForm"
      class="chat-bubble agent bg-n-slate-3 dark:bg-n-solid-3 text-n-slate-12"
    >
      {{ message }}
    </div>
    <ChatForm
      v-else-if="isForm && !messageContentAttributes.submitted_values"
      :title="message"
      :items="messageContentAttributes.items"
      :button-label="messageContentAttributes.button_label"
      :language="messageContentAttributes.contact_form_locale"
      :submitted-values="messageContentAttributes.submitted_values"
      @started="onFormStarted"
      @submit="onFormSubmit"
    />
    <!-- Products arrive as one message carrying every card, so they read as a carousel rather
         than a column the visitor has to scroll the whole conversation past. -->
    <ChatCards v-if="isCards" :items="messageContentAttributes.items" />
    <div v-if="isArticle">
      <ChatArticle :items="messageContentAttributes.items" />
    </div>
    <CustomerSatisfaction
      v-if="isCSAT"
      :message-content-attributes="messageContentAttributes.submitted_values"
      :display-type="messageContentAttributes.display_type"
      :message="message"
      :message-id="messageId"
    />
  </div>
</template>
