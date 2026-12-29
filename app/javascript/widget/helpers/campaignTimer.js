import store from '../store';
class CampaignTimer {
  constructor() {
    this.campaignTimers = [];
    this.revision = 0;
  }

  initTimers = ({ campaigns }, websiteToken) => {
    this.clearTimers();
    this.revision += 1;
    const { revision } = this;
    campaigns.forEach(campaign => {
      const { timeOnPage, id: campaignId } = campaign;
      this.campaignTimers[campaignId] = setTimeout(() => {
        store.dispatch('campaign/startCampaign', {
          campaignId,
          websiteToken,
          revision,
        });
      }, timeOnPage * 1000);
    });
  };

  clearTimers = () => {
    this.campaignTimers.forEach(timerId => {
      clearTimeout(timerId);
      this.campaignTimers[timerId] = null;
    });
  };
}
export default new CampaignTimer();
