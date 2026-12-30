<script>
import { mapGetters, mapActions } from 'vuex';
import { setHeader } from 'widget/helpers/axios';
import addHours from 'date-fns/addHours';
import { IFrameHelper, RNHelper } from 'widget/helpers/utils';
import configMixin from './mixins/configMixin';
import { getLocale } from './helpers/urlParamsHelper';
import { getLanguageDirection } from 'dashboard/components/widgets/conversation/advancedFilterItems/languages';
import { isEmptyObject } from 'widget/helpers/utils';
import Spinner from 'shared/components/Spinner.vue';
import {
  getExtraSpaceToScroll,
  loadedEventConfig,
} from './helpers/IframeEventHelper';
import {
  ON_AGENT_MESSAGE_RECEIVED,
  ON_CAMPAIGN_MESSAGE_CLICK,
  ON_UNREAD_MESSAGE_CLICK,
} from './constants/widgetBusEvents';
import { useDarkMode } from 'widget/composables/useDarkMode';
import { useRouter } from 'vue-router';
import { useAvailability } from 'widget/composables/useAvailability';
import { SDK_SET_BUBBLE_VISIBILITY } from '../shared/constants/sharedFrameEvents';
import { emitter } from 'shared/helpers/mitt';
import { getWidgetForegroundColor } from 'shared/helpers/colorHelper';
import { recordWebsiteActivity, setArrival } from './api/websiteActivity';
import PreviewLauncher from './components/PreviewLauncher.vue';
import { startWidgetAttention } from './composables/useWidgetAttention';
import { attentionState } from './helpers/attentionState';
import {
  isPreviewMode,
  previewState,
  setWidgetColorVariables,
  startPreview,
  PREVIEW_VIEWS,
} from './helpers/previewMode';

export default {
  name: 'App',
  components: {
    PreviewLauncher,
    Spinner,
  },
  mixins: [configMixin],
  setup() {
    const { prefersDarkMode } = useDarkMode();
    const router = useRouter();
    const { isInWorkingHours } = useAvailability();

    return {
      prefersDarkMode,
      router,
      isInWorkingHours,
      isPreview: isPreviewMode(),
    };
  },
  data() {
    return {
      isMobile: false,
      campaignsSnoozedTill: undefined,
    };
  },
  computed: {
    ...mapGetters({
      activeCampaign: 'campaign/getActiveCampaign',
      conversationSize: 'conversation/getConversationSize',
      hideMessageBubble: 'appConfig/getHideMessageBubble',
      isFetchingList: 'conversation/getIsFetchingList',
      isRightAligned: 'appConfig/isRightAligned',
      isWidgetOpen: 'appConfig/getIsWidgetOpen',
      messageCount: 'conversation/getMessageCount',
      unreadMessageCount: 'conversation/getUnreadMessageCount',
      isWidgetStyleFlat: 'appConfig/isWidgetStyleFlat',
      showUnreadMessagesDialog: 'appConfig/getShowUnreadMessagesDialog',
    }),
    isIFrame() {
      return IFrameHelper.isIFrame();
    },
    isRNWebView() {
      return RNHelper.isRNWebView();
    },
    isRTL() {
      return this.$root.$i18n.locale
        ? getLanguageDirection(this.$root.$i18n.locale)
        : false;
    },
    isUnreadOrCampaignView() {
      return ['unread-messages', 'campaigns'].includes(this.$route.name);
    },
    showsPreviewLauncher() {
      return this.isPreview && previewState.view === PREVIEW_VIEWS.LAUNCHER;
    },
  },
  watch: {
    activeCampaign() {
      this.setCampaignView();
    },
    // Keep the notification dot in sync with the unread count. The SDK ignores
    // dot updates while the bubble is hidden, so refresh it when it is back.
    unreadMessageCount() {
      this.handleUnreadNotificationDot();
    },
    hideMessageBubble() {
      this.handleUnreadNotificationDot();
    },
    isRTL: {
      immediate: true,
      handler(value) {
        document.documentElement.dir = value ? 'rtl' : 'ltr';
      },
    },
  },
  mounted() {
    const { websiteToken, locale, widgetColor, widgetTextColor } =
      window.chatwootWebChannel;
    const resolvedWidgetTextColor =
      widgetTextColor || getWidgetForegroundColor(widgetColor);
    this.setLocale(locale);
    this.setWidgetColor(widgetColor);
    this.setWidgetTextColor(resolvedWidgetTextColor);
    setWidgetColorVariables(widgetColor, resolvedWidgetTextColor);
    if (this.isPreview) {
      startPreview({
        store: this.$store,
        router: this.router,
        t: this.$t,
        setLocale: this.setLocale,
      });
      return;
    }
    setHeader(window.authToken);
    if (this.isIFrame) {
      this.registerListeners();
      this.sendLoadedEvent();
    } else {
      this.fetchOldConversations();
      this.fetchAvailableAgents(websiteToken);
      this.setLocale(getLocale(window.location.search));
    }
    if (this.isRNWebView) {
      this.registerListeners();
      this.sendRNWebViewLoadedEvent();
    }
    this.$store.dispatch('conversationAttributes/getAttributes');
    this.registerUnreadEvents();
    this.registerCampaignEvents();
    startWidgetAttention({ store: this.$store, router: this.router });
  },
  methods: {
    ...mapActions('appConfig', [
      'setAppConfig',
      'setReferrerHost',
      'setWidgetColor',
      'setWidgetTextColor',
      'setBubbleVisibility',
      'setColorScheme',
    ]),
    ...mapActions('conversation', ['fetchOldConversations']),
    ...mapActions('campaign', [
      'initCampaigns',
      'executeCampaign',
      'resetCampaign',
      'selectResponse',
    ]),
    ...mapActions('agent', ['fetchAvailableAgents']),
    scrollConversationToBottom() {
      const container = this.$el.querySelector('.conversation-wrap');
      container.scrollTop = container.scrollHeight;
    },
    setBubbleLabel() {
      IFrameHelper.sendMessage({
        event: 'setBubbleLabel',
        label: this.$t('BUBBLE.LABEL'),
      });
    },
    setIframeHeight(isFixedHeight) {
      this.$nextTick(() => {
        const extraHeight = getExtraSpaceToScroll();
        IFrameHelper.sendMessage({
          event: 'updateIframeHeight',
          isFixedHeight,
          extraHeight,
        });
      });
    },
    setLocale(localeWithVariation) {
      if (!localeWithVariation) return;
      const { enabledLanguages } = window.chatwootWebChannel;
      const localeWithoutVariation = localeWithVariation.split('_')[0];
      const hasLocaleWithoutVariation = enabledLanguages.some(
        lang => lang.iso_639_1_code === localeWithoutVariation
      );
      const hasLocaleWithVariation = enabledLanguages.some(
        lang => lang.iso_639_1_code === localeWithVariation
      );

      if (hasLocaleWithVariation) {
        this.$root.$i18n.locale = localeWithVariation;
      } else if (hasLocaleWithoutVariation) {
        this.$root.$i18n.locale = localeWithoutVariation;
      }
    },
    registerUnreadEvents() {
      // Read state follows what is on screen; see useWidgetAttention.
      emitter.on(ON_AGENT_MESSAGE_RECEIVED, () => this.setUnreadView());
      emitter.on('hide-preview-card', () => this.hidePreviewCard());
      emitter.on(ON_UNREAD_MESSAGE_CLICK, () => {
        this.router
          .replace({ name: 'messages' })
          .then(() => this.openFromPreviewCard());
      });
    },
    registerCampaignEvents() {
      emitter.on(
        ON_CAMPAIGN_MESSAGE_CLICK,
        ({ campaignId, selectedResponse }) => {
          this.selectResponse(selectedResponse);

          if (this.shouldShowPreChatForm) {
            this.router.replace({ name: 'prechat-form' });
          } else {
            this.router.replace({ name: 'messages' });
            emitter.emit('execute-campaign', {
              campaignId,
              selectedResponse,
            });
          }
          this.openFromPreviewCard();
        }
      );
      emitter.on('execute-campaign', campaignDetails => {
        const { customAttributes, campaignId, selectedResponse } =
          campaignDetails;
        const { websiteToken } = window.chatwootWebChannel;
        this.executeCampaign({
          campaignId,
          websiteToken,
          customAttributes,
          selectedResponse,
        });
        this.router.replace({ name: 'messages' });
      });
      emitter.on('snooze-campaigns', () => {
        const expireBy = addHours(new Date(), 1);
        this.campaignsSnoozedTill = Number(expireBy);
      });
    },
    setCampaignView() {
      const { messageCount, activeCampaign } = this;
      const shouldSnoozeCampaign =
        this.campaignsSnoozedTill && this.campaignsSnoozedTill > Date.now();
      const isCampaignReadyToExecute =
        !isEmptyObject(activeCampaign) &&
        !messageCount &&
        !shouldSnoozeCampaign;
      if (this.isIFrame && isCampaignReadyToExecute) {
        this.router.replace({ name: 'campaigns' }).then(() => {
          this.setIframeHeight(true);
          IFrameHelper.sendMessage({ event: 'setUnreadMode' });
        });
      }
    },
    setUnreadView() {
      const { unreadMessageCount } = this;
      if (!this.showUnreadMessagesDialog || !this.isIFrame) return;

      // The unread view marks the widget as open, so only the route tells us it
      // is already on screen. Resize it, else the new message gets cut off.
      if (this.$route.name === 'unread-messages') {
        this.setIframeHeight(true);
        return;
      }

      const [preview] =
        this.$store.getters['conversation/getUnreadTextMessages'];
      const dismissed =
        preview?.previewKey === attentionState.previewDismissedKey;
      if (unreadMessageCount > 0 && !this.isWidgetOpen && !dismissed) {
        this.router.replace({ name: 'unread-messages' }).then(() => {
          this.setIframeHeight(true);
          IFrameHelper.sendMessage({ event: 'setUnreadMode' });
        });
      }
    },
    // Closing the card keeps the unread badge: the reply is still unread.
    hidePreviewCard() {
      this.unsetUnreadView();
      this.router.replace({ name: 'home' });
    },
    openFromPreviewCard() {
      this.unsetUnreadView();
      if (!this.isIFrame || this.isWidgetOpen) return;

      // Known here first: an unread reply must not bring the card back while the page opens the chat.
      this.$store.dispatch('appConfig/toggleWidgetOpen', true);
      // Pages can still run an older script, and this event opens a closed chat in all of them.
      IFrameHelper.sendMessage({ event: 'toggleBubble' });
    },
    unsetUnreadView() {
      if (this.isIFrame) {
        IFrameHelper.sendMessage({ event: 'resetUnreadMode' });
        this.setIframeHeight(false);
      }
    },
    handleUnreadNotificationDot() {
      const { unreadMessageCount } = this;
      if (this.isIFrame) {
        IFrameHelper.sendMessage({
          event: 'handleNotificationDot',
          unreadMessageCount,
        });
      }
    },
    createWidgetEvents(message) {
      const { eventName } = message;
      const isWidgetTriggerEvent = eventName === 'webwidget.triggered';
      if (
        isWidgetTriggerEvent &&
        ['unread-messages', 'campaigns'].includes(this.$route.name)
      ) {
        return;
      }
      this.$store.dispatch('events/create', { name: eventName });
    },
    registerListeners() {
      const { websiteToken } = window.chatwootWebChannel;
      window.addEventListener('message', e => {
        if (!IFrameHelper.isAValidEvent(e)) {
          return;
        }
        const message = IFrameHelper.getMessage(e);
        if (message.event === 'config-set') {
          this.setLocale(message.locale);
          this.setBubbleLabel();
          this.fetchOldConversations().then(() => {
            this.setUnreadView();
            if (this.messageCount) recordWebsiteActivity();
            if (message.showHome === false) this.skipHomeScreen();
          });
          this.fetchAvailableAgents(websiteToken);
          this.setAppConfig(message);
          this.$store.dispatch('contacts/get');
          this.setCampaignReadData(message.campaignsSnoozedTill);
        } else if (message.event === 'widget-visible') {
          this.scrollConversationToBottom();
        } else if (message.event === 'change-url') {
          const { referrerURL, referrerHost, pageTitle } = message;
          if (
            this.activeCampaign.trigger_rules?.product_prompt &&
            window.referrerURL !== referrerURL
          ) {
            this.$store.dispatch('campaign/resetCampaign');
            emitter.emit('hide-preview-card');
          }
          this.initCampaigns({
            currentURL: referrerURL,
            websiteToken,
            isInBusinessHours: this.isInWorkingHours,
          });
          window.referrerURL = referrerURL;
          window.referrerPageTitle = pageTitle || '';
          setArrival(message.arrival);
          this.setReferrerHost(referrerHost);
          if (this.messageCount) recordWebsiteActivity();
        } else if (message.event === 'toggle-close-button') {
          this.isMobile = message.isMobile;
        } else if (message.event === 'push-event') {
          this.createWidgetEvents(message);
        } else if (message.event === 'set-label') {
          this.$store.dispatch('conversationLabels/create', message.label);
        } else if (message.event === 'remove-label') {
          this.$store.dispatch('conversationLabels/destroy', message.label);
        } else if (message.event === 'set-user') {
          this.$store.dispatch('contacts/setUser', message);
        } else if (message.event === 'set-custom-attributes') {
          this.$store.dispatch(
            'contacts/setCustomAttributes',
            message.customAttributes
          );
        } else if (message.event === 'delete-custom-attribute') {
          this.$store.dispatch(
            'contacts/deleteCustomAttribute',
            message.customAttribute
          );
        } else if (message.event === 'set-conversation-custom-attributes') {
          this.$store.dispatch(
            'conversation/setCustomAttributes',
            message.customAttributes
          );
        } else if (message.event === 'delete-conversation-custom-attribute') {
          this.$store.dispatch(
            'conversation/deleteCustomAttribute',
            message.customAttribute
          );
        } else if (message.event === 'set-locale') {
          this.setLocale(message.locale);
          this.setBubbleLabel();
        } else if (message.event === 'set-color-scheme') {
          this.setColorScheme(message.darkMode);
        } else if (message.event === 'toggle-open') {
          this.$store.dispatch('appConfig/toggleWidgetOpen', message.isOpen);
          if (message.isOpen) {
            this.$store.dispatch('conversation/revealPacedReplies');
          }

          const shouldShowMessageView =
            ['home', 'unread-messages'].includes(this.$route.name) &&
            message.isOpen &&
            this.messageCount;
          // Opening from the launcher while the preview card shows: the card becomes the chat.
          if (message.isOpen && this.isUnreadOrCampaignView) {
            this.unsetUnreadView();
            if (this.$route.name === 'campaigns') {
              this.router.replace({ name: 'home' });
            }
          }
          const shouldShowHomeView =
            !message.isOpen &&
            ['unread-messages', 'campaigns'].includes(this.$route.name);

          if (shouldShowMessageView) {
            this.router.replace({ name: 'messages' });
          }
          if (shouldShowHomeView) this.hidePreviewCard();
          if (!message.isOpen) {
            this.resetCampaign();
          }
        } else if (message.event === SDK_SET_BUBBLE_VISIBILITY) {
          this.setBubbleVisibility(message.hideMessageBubble);
        }
      });
    },
    // The install snippet can open the widget straight into the conversation.
    skipHomeScreen() {
      if (this.$route.name !== 'home') return;
      const showsPreChatForm =
        this.shouldShowPreChatForm && !this.conversationSize;
      this.router.replace({
        name: showsPreChatForm ? 'prechat-form' : 'messages',
      });
    },
    sendLoadedEvent() {
      IFrameHelper.sendMessage(loadedEventConfig());
    },
    sendRNWebViewLoadedEvent() {
      RNHelper.sendMessage(loadedEventConfig());
    },
    setCampaignReadData(snoozedTill) {
      if (snoozedTill) {
        this.campaignsSnoozedTill = Number(snoozedTill);
      }
    },
  },
};
</script>

<template>
  <div
    v-if="!conversationSize && isFetchingList"
    class="flex items-center justify-center flex-1 h-full bg-n-background"
    :class="{ dark: prefersDarkMode }"
  >
    <Spinner size="" />
  </div>
  <div
    v-else
    class="flex flex-col justify-end h-full"
    :class="{
      'is-mobile': isMobile,
      'is-widget-right': isRightAligned,
      'is-bubble-hidden': hideMessageBubble,
      'is-flat-design': isWidgetStyleFlat,
      'bg-n-solid-1': !isUnreadOrCampaignView,
      dark: prefersDarkMode,
    }"
  >
    <PreviewLauncher v-if="showsPreviewLauncher" />
    <router-view v-else />
  </div>
</template>

<style lang="scss">
@import 'widget/assets/scss/woot.scss';
</style>
