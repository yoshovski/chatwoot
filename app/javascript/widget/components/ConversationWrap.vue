<script>
import ChatMessage from 'widget/components/ChatMessage.vue';
import AgentTypingBubble from 'widget/components/AgentTypingBubble.vue';
import ConversationStarters from 'widget/components/ConversationStarters.vue';
import DateSeparator from 'shared/components/DateSeparator.vue';
import Spinner from 'shared/components/Spinner.vue';
import { useDarkMode } from 'widget/composables/useDarkMode';
import { useMessageFormatter } from 'shared/composables/useMessageFormatter';
import { MESSAGE_TYPE } from 'shared/constants/messages';
import { mapActions, mapGetters } from 'vuex';

// A reply taller than the window is anchored at its start, so a product card
// that follows the answer doesn't push the answer out of view.
const REPLY_TOP_OFFSET = 16;
const MAX_LIVE_MESSAGES = 3;

export default {
  name: 'ConversationWrap',
  components: {
    ChatMessage,
    AgentTypingBubble,
    ConversationStarters,
    DateSeparator,
    Spinner,
  },
  props: {
    groupedMessages: {
      type: Array,
      default: () => [],
    },
  },
  setup() {
    const { darkMode } = useDarkMode();
    const { formatMessage } = useMessageFormatter();
    return { darkMode, formatMessage };
  },
  data() {
    return {
      previousScrollHeight: 0,
      previousConversationSize: 0,
    };
  },
  computed: {
    ...mapGetters({
      earliestMessage: 'conversation/getEarliestMessage',
      lastMessage: 'conversation/getLastMessage',
      allMessagesLoaded: 'conversation/getAllMessagesLoaded',
      isFetchingList: 'conversation/getIsFetchingList',
      isCreating: 'conversation/getIsCreating',
      siteWelcome: 'appConfig/getWelcomeTagline',
      conversationSize: 'conversation/getConversationSize',
      isAgentTyping: 'conversation/getIsAgentTyping',
      conversationAttributes: 'conversationAttributes/getConversationParams',
    }),
    colorSchemeClass() {
      return `${this.darkMode === 'dark' ? 'dark-scheme' : 'light-scheme'}`;
    },
    isEmpty() {
      // A clicked campaign opens the chat before its message arrives.
      const { campaignHasExecuted } = this.$store.state.campaign;
      return (
        !this.conversationSize &&
        !this.isFetchingList &&
        !this.isCreating &&
        !campaignHasExecuted
      );
    },
    openingLine() {
      return this.formatMessage(
        this.siteWelcome ||
          window.chatwootWebChannel?.welcomeTagline ||
          this.$t('WELCOME.DESCRIPTION')
      );
    },
    starters() {
      return window.chatwootWebChannel?.conversationStarters || [];
    },
    showStatusIndicator() {
      const { status } = this.conversationAttributes;
      const isConversationInPendingStatus = status === 'pending';
      const isLastMessageIncoming = this.isCustomerTurn(this.lastMessage);
      return (
        this.isAgentTyping ||
        (isConversationInPendingStatus && isLastMessageIncoming)
      );
    },
  },
  watch: {
    allMessagesLoaded() {
      this.previousScrollHeight = 0;
    },
  },
  mounted() {
    this.$el.addEventListener('scroll', this.handleScroll);
    this.scrollToBottom();
  },
  updated() {
    if (this.previousConversationSize !== this.conversationSize) {
      const newMessages = this.conversationSize - this.previousConversationSize;
      const isLiveUpdate =
        this.previousConversationSize > 0 &&
        newMessages > 0 &&
        newMessages <= MAX_LIVE_MESSAGES;
      this.previousConversationSize = this.conversationSize;
      if (isLiveUpdate) {
        this.scrollToLatestReply();
      } else {
        this.scrollToBottom();
      }
    }
  },
  unmounted() {
    this.$el.removeEventListener('scroll', this.handleScroll);
  },
  methods: {
    ...mapActions('conversation', ['fetchOldConversations', 'sendMessage']),
    scrollToBottom() {
      const container = this.$el;
      container.scrollTop = container.scrollHeight - this.previousScrollHeight;
      this.previousScrollHeight = 0;
    },
    scrollToLatestReply() {
      const replyStart = this.latestReplyStart();
      if (!replyStart) {
        this.scrollToBottom();
        return;
      }

      const container = this.$el;
      const replyTop =
        replyStart.getBoundingClientRect().top -
        container.getBoundingClientRect().top +
        container.scrollTop;
      const fitsInView =
        container.scrollHeight - replyTop <= container.clientHeight;
      container.scrollTop = fitsInView
        ? container.scrollHeight
        : replyTop - REPLY_TOP_OFFSET;
    },
    isCustomerTurn(message) {
      return (
        message?.message_type === MESSAGE_TYPE.INCOMING ||
        Boolean(message?.content_attributes?.submitted_values?.length) ||
        Boolean(message?.content_attributes?.submitted_email)
      );
    },
    latestReplyStart() {
      const messages = this.groupedMessages.flatMap(group => group.messages);
      const reversedCustomerIndex = [...messages]
        .reverse()
        .findIndex(message => this.isCustomerTurn(message));
      if (reversedCustomerIndex <= 0) return null;

      const replyStart = messages[messages.length - reversedCustomerIndex];
      return this.$el.querySelector(`#cwmsg-${replyStart.id}`);
    },
    handleScroll() {
      if (
        this.isFetchingList ||
        this.allMessagesLoaded ||
        !this.conversationSize
      ) {
        return;
      }

      if (this.$el.scrollTop < 100) {
        this.fetchOldConversations({ before: this.earliestMessage.id });
        this.previousScrollHeight = this.$el.scrollHeight;
      }
    },
  },
};
</script>

<template>
  <div class="conversation--container" :class="colorSchemeClass">
    <div class="conversation-wrap" :class="{ 'is-typing': isAgentTyping }">
      <div v-if="isFetchingList" class="message--loader">
        <Spinner />
      </div>
      <div
        v-for="groupedMessage in groupedMessages"
        :key="groupedMessage.date"
        class="messages-wrap"
      >
        <DateSeparator :date="groupedMessage.date" />
        <ChatMessage
          v-for="message in groupedMessage.messages"
          :key="message.id"
          :message="message"
        />
      </div>
      <div
        v-if="isEmpty && !showStatusIndicator"
        class="flex flex-col gap-3 px-2"
        data-testid="chat-opening"
      >
        <div
          v-dompurify-html="openingLine"
          class="chat-bubble agent self-start bg-n-slate-3 text-n-slate-12 dark:bg-n-solid-3"
        />
        <ConversationStarters
          :starters="starters"
          @select="starter => sendMessage({ content: starter.title })"
        />
      </div>
      <AgentTypingBubble v-if="showStatusIndicator" />
    </div>
  </div>
</template>

<style scoped lang="scss">
.conversation--container {
  display: flex;
  flex-direction: column;
  flex: 1;
  overflow-y: auto;
  overflow-x: hidden;
  color-scheme: light dark;

  &.light-scheme {
    color-scheme: light;
  }

  &.dark-scheme {
    color-scheme: dark;
  }
}

.conversation-wrap {
  flex: 1;
  @apply px-2 pt-8 pb-2;
}

.message--loader {
  text-align: center;
}
</style>
