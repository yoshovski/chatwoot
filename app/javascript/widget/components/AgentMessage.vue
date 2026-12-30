<script>
import { mapGetters } from 'vuex';
import UserMessage from 'widget/components/UserMessage.vue';
import AgentMessageBubble from 'widget/components/AgentMessageBubble.vue';
import MessageReplyButton from 'widget/components/MessageReplyButton.vue';
import { messageStamp } from 'shared/helpers/timeHelper';
import ImageBubble from 'widget/components/ImageBubble.vue';
import VideoBubble from 'widget/components/VideoBubble.vue';
import FileBubble from 'widget/components/FileBubble.vue';
import Avatar from 'dashboard/components-next/avatar/Avatar.vue';
import { MESSAGE_TYPE } from 'widget/helpers/constants';
import configMixin from '../mixins/configMixin';
import messageMixin from '../mixins/messageMixin';
import { isASubmittedFormMessage } from 'shared/helpers/MessageTypeHelper';
import ReplyToChip from 'widget/components/ReplyToChip.vue';
import { BUS_EVENTS } from 'shared/constants/busEvents';
import { emitter } from 'shared/helpers/mitt';

export default {
  name: 'AgentMessage',
  components: {
    AgentMessageBubble,
    ImageBubble,
    VideoBubble,
    Avatar,
    UserMessage,
    FileBubble,
    MessageReplyButton,
    ReplyToChip,
  },
  mixins: [configMixin, messageMixin],
  props: {
    message: {
      type: Object,
      default: () => {},
    },
    replyTo: {
      type: Object,
      default: () => {},
    },
  },
  data() {
    return {
      hasImageError: false,
      hasVideoError: false,
    };
  },
  computed: {
    shouldDisplayAgentMessage() {
      if (
        this.contentType === 'input_select' &&
        this.messageContentAttributes.submitted_values &&
        !this.message.content
      ) {
        return false;
      }
      if (
        this.contentType === 'input_select' &&
        this.messageContentAttributes.items?.length &&
        !this.hideOptions
      ) {
        return true;
      }
      return this.message.content;
    },
    readableTime() {
      const { created_at: createdAt = '' } = this.message;
      return messageStamp(createdAt, 'LLL d yyyy, h:mm a');
    },
    messageType() {
      const { message_type: type = 1 } = this.message;
      return type;
    },
    contentType() {
      const { content_type: type = '' } = this.message;
      return type;
    },
    ...mapGetters({ lastMessage: 'conversation/getLastReplyMessage' }),
    isLatestMessage() {
      return this.lastMessage?.id === this.message.id;
    },
    // Choices answer the newest question, so they go once someone has replied. A message
    // whose choices are gone is an ordinary message and gets the reply control like any other.
    hideOptions() {
      return (
        !!this.messageContentAttributes?.submitted_values?.length ||
        !this.isLatestMessage
      );
    },
    isOptions() {
      return this.contentType === 'input_select';
    },
    isCards() {
      return this.contentType === 'cards';
    },
    isAiAssistant() {
      return this.message.sender?.type === 'captain_assistant';
    },
    isCampaignMessage() {
      return !!this.message.campaign_id;
    },
    agentName() {
      if (this.message.sender) {
        return this.message.sender.available_name || this.message.sender.name;
      }

      if (this.message.additional_attributes?.sender_name) {
        return this.message.additional_attributes.sender_name;
      }

      if (this.useInboxAvatarForBot) {
        return this.channelConfig.websiteName;
      }

      return this.$t('UNREAD_VIEW.BOT');
    },
    avatarUrl() {
      const displayImage = this.useInboxAvatarForBot
        ? this.inboxAvatarUrl
        : '/assets/images/chatwoot_bot.png';

      if (this.message.message_type === MESSAGE_TYPE.TEMPLATE) {
        return displayImage;
      }

      if (this.message.sender?.avatar_url) {
        return this.message.sender.avatar_url;
      }

      if (this.isAiAssistant) {
        return '/assets/images/dashboard/captain/ai-agent-avatar.svg';
      }

      if (this.message.sender) {
        return this.message.sender.avatar_url || displayImage;
      }

      return (
        this.message.additional_attributes?.sender_avatar_url || displayImage
      );
    },
    hasRecordedResponse() {
      return (
        this.messageContentAttributes.submitted_email ||
        (this.messageContentAttributes.submitted_values?.length &&
          !['form', 'input_csat'].includes(this.contentType))
      );
    },
    // A click is stored on the message that holds the buttons, so a reply to it refers to that message.
    responseMessage() {
      const { id } = this.message;
      if (this.messageContentAttributes.submitted_email) {
        return { id, content: this.messageContentAttributes.submitted_email };
      }

      if (this.messageContentAttributes.submitted_values) {
        if (this.contentType === 'input_select') {
          const [selectionOption = {}] =
            this.messageContentAttributes.submitted_values;
          // Suggestion buttons show a short title and send their value, the full question.
          if (this.messageContentAttributes.submit_value) {
            return {
              id,
              content: selectionOption.value || selectionOption.title,
            };
          }
          return {
            id,
            content: selectionOption.title || selectionOption.value,
          };
        }
      }
      return '';
    },
    isASubmittedForm() {
      return isASubmittedFormMessage(this.message);
    },
    submittedFormValues() {
      return this.messageContentAttributes.submitted_values.map(
        submittedValue => ({
          id: submittedValue.name,
          content: submittedValue.value,
        })
      );
    },
    wrapClass() {
      return {
        'has-text': this.shouldDisplayAgentMessage,
      };
    },
    hasReplyTo() {
      return this.replyTo && (this.replyTo.content || this.replyTo.attachments);
    },
  },
  watch: {
    message() {
      this.hasImageError = false;
      this.hasVideoError = false;
    },
  },
  mounted() {
    this.hasImageError = false;
    this.hasVideoError = false;
  },
  methods: {
    onImageLoadError() {
      this.hasImageError = true;
    },
    onVideoLoadError() {
      this.hasVideoError = true;
    },
    toggleReply() {
      emitter.emit(BUS_EVENTS.TOGGLE_REPLY_TO_MESSAGE, this.message);
    },
  },
};
</script>

<template>
  <div
    class="agent-message-wrap"
    :class="{
      'has-response': hasRecordedResponse || isASubmittedForm,
    }"
  >
    <div
      v-if="!isASubmittedForm"
      class="agent-message group"
      :class="{ 'has-carousel': isCards }"
    >
      <div class="avatar-wrap" :class="{ '!self-start !mt-4': isOptions }">
        <div class="user-thumbnail-box" :class="{ '!mt-0': isOptions }">
          <Avatar
            v-if="
              !isCampaignMessage && (message.showAvatar || hasRecordedResponse)
            "
            :src="avatarUrl"
            :size="24"
            :name="agentName"
            rounded-full
          />
        </div>
      </div>
      <div class="message-wrap">
        <div v-if="hasReplyTo" class="flex mt-2 mb-1 text-xs">
          <ReplyToChip :reply-to="replyTo" />
        </div>
        <div class="flex w-full gap-1 min-w-0">
          <div
            class="space-y-2 min-w-0"
            :class="{
              'w-full':
                contentType === 'form' &&
                !messageContentAttributes?.submitted_values,
            }"
          >
            <AgentMessageBubble
              v-if="shouldDisplayAgentMessage"
              :content-type="contentType"
              :message-content-attributes="messageContentAttributes"
              :message-id="message.id"
              :message-type="messageType"
              :message="message.content"
              :agent-name="agentName"
              :hide-options="hideOptions"
              :show-agent-name="
                isOptions &&
                !isCampaignMessage &&
                (message.showAvatar || hasRecordedResponse)
              "
            />
            <div
              v-if="hasAttachments"
              class="space-y-2 chat-bubble has-attachment agent bg-n-slate-3 dark:bg-n-solid-3"
              :class="wrapClass"
            >
              <div
                v-for="attachment in message.attachments"
                :key="attachment.id"
              >
                <ImageBubble
                  v-if="attachment.file_type === 'image' && !hasImageError"
                  :url="attachment.data_url"
                  :thumb="attachment.data_url"
                  :readable-time="readableTime"
                  @error="onImageLoadError"
                />

                <VideoBubble
                  v-if="attachment.file_type === 'video' && !hasVideoError"
                  :url="attachment.data_url"
                  :readable-time="readableTime"
                  @error="onVideoLoadError"
                />

                <audio
                  v-else-if="attachment.file_type === 'audio'"
                  controls
                  class="h-10 dark:invert"
                >
                  <source :src="attachment.data_url" />
                </audio>
                <FileBubble v-else :url="attachment.data_url" />
              </div>
            </div>
          </div>
          <div class="flex flex-col justify-end">
            <MessageReplyButton
              v-if="!isOptions || hideOptions"
              class="transition-opacity delay-75 opacity-0 group-hover:opacity-100 sm:opacity-0"
              @click="toggleReply"
            />
          </div>
        </div>
        <p
          v-if="
            !isOptions &&
            !isCampaignMessage &&
            (message.showAvatar || hasRecordedResponse)
          "
          class="agent-name text-n-slate-11"
        >
          {{ agentName }}
        </p>
      </div>
    </div>

    <UserMessage
      v-if="hasRecordedResponse"
      class="mt-3"
      :message="responseMessage"
    />
    <div v-if="isASubmittedForm">
      <UserMessage
        v-for="submittedValue in submittedFormValues"
        :key="submittedValue.id"
        :message="submittedValue"
      />
    </div>
  </div>
</template>
