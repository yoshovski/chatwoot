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
const AT_BOTTOM_TOLERANCE = 40;
const SAME_REPLY_SECONDS = 10;

// The bubbles of one reply are read together, also a contact form that follows a fixed message without a reply id.
// A follow-up, or the next message of a colleague, stands on its own.
const isSameReply = (earlier, later) => {
  const [earlierId, laterId] = [earlier, later].map(
    message => message.additional_attributes?.captain_reply_id
  );
  // The out-of-office message is sent together with a reply. What a colleague writes is not.
  const isAutomatic = later.message_type === MESSAGE_TYPE.TEMPLATE;
  if (earlierId && !isAutomatic) return earlierId === laterId;
  return later.created_at - earlier.created_at <= SAME_REPLY_SECONDS;
};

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
      previousLastId: null,
      shownReplyId: null,
      placedAt: null,
      isFollowing: true,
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
    this.previousConversationSize = this.conversationSize;
    this.previousLastId = this.lastMessage?.id;
    this.shownReplyId = this.latestReplyStart()?.id;
    this.scrollToBottom();
  },
  beforeUpdate() {
    // A visitor at the bottom, or who did not scroll since we placed the chat, follows it. Anyone else is reading.
    const { scrollHeight, scrollTop, clientHeight } = this.$el;
    this.isFollowing =
      scrollHeight - scrollTop - clientHeight <= AT_BOTTOM_TOLERANCE ||
      (this.placedAt !== null && Math.abs(scrollTop - this.placedAt) <= 1);
  },
  updated() {
    if (this.previousConversationSize !== this.conversationSize) {
      const newMessages = this.conversationSize - this.previousConversationSize;
      // With the same last message, older ones were added above.
      const isLiveUpdate =
        this.previousConversationSize > 0 &&
        newMessages > 0 &&
        newMessages <= MAX_LIVE_MESSAGES &&
        this.lastMessage?.id !== this.previousLastId;
      const replyId = this.latestReplyStart()?.id;
      const isSameReplyAsBefore = replyId && replyId === this.shownReplyId;
      this.previousConversationSize = this.conversationSize;
      this.previousLastId = this.lastMessage?.id;
      this.shownReplyId = replyId;
      if (!isLiveUpdate || !replyId) {
        this.scrollToBottom();
      } else if (isSameReplyAsBefore) {
        this.followReply();
      } else {
        this.scrollToReply();
      }
    } else if (this.showStatusIndicator && !this.isFetchingList) {
      // The typing bubble appears below the last message.
      this.followReply();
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
      // Older messages were added above what the visitor is reading.
      this.placedAt = this.previousScrollHeight ? null : container.scrollTop;
      this.previousScrollHeight = 0;
    },
    placeAt(position) {
      this.$el.scrollTop = position;
      this.placedAt = this.$el.scrollTop;
    },
    // The start of the latest reply, or its end when all of it fits in the window.
    scrollToReply() {
      const { top, fitsInView } = this.latestReplyPosition();
      this.placeAt(fitsInView ? this.$el.scrollHeight : top - REPLY_TOP_OFFSET);
    },
    // More of a reply that is already shown. It never scrolls up: the visitor may have read past its start.
    followReply() {
      if (!this.isFollowing) return;

      const { scrollTop, scrollHeight } = this.$el;
      const { top, fitsInView } = this.latestReplyPosition();
      const isPastStart = scrollTop > top + 1;
      this.placeAt(
        fitsInView || isPastStart
          ? scrollHeight
          : Math.max(scrollTop, top - REPLY_TOP_OFFSET)
      );
    },
    latestReplyPosition() {
      const container = this.$el;
      const start = this.latestReplyStart();
      const element = start && container.querySelector(`#cwmsg-${start.id}`);
      if (!element) return { top: 0, fitsInView: true };

      const top =
        element.getBoundingClientRect().top -
        container.getBoundingClientRect().top +
        container.scrollTop;
      return {
        top,
        fitsInView: container.scrollHeight - top <= container.clientHeight,
      };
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
      let start = messages.length - 1;
      if (start < 0 || this.isCustomerTurn(messages[start])) return null;

      while (
        start > 0 &&
        !this.isCustomerTurn(messages[start - 1]) &&
        isSameReply(messages[start - 1], messages[start])
      )
        start -= 1;
      return messages[start];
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
