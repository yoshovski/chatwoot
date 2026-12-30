import { mount } from '@vue/test-utils';

vi.mock('shared/composables/useBranding', () => ({
  useBranding: () => ({
    replaceInstallationName: text => text.replace(/chatwoot/gi, 'ChatOctave'),
  }),
}));

const mountBranding = async props => {
  window.globalConfig = {
    BRAND_NAME: 'ChatOctave',
    WIDGET_BRAND_URL: 'https://chatoctave.test',
  };
  vi.resetModules();
  const { default: Branding } = await import('../Branding.vue');
  return mount(Branding, {
    props,
    global: {
      mocks: {
        $t: () => 'Powered by Chatwoot',
        $store: { getters: {} },
      },
    },
  });
};

describe('Branding', () => {
  it('says that an AI answers where an AI agent is connected', async () => {
    const wrapper = await mountBranding({ hasAiAgent: true });
    expect(wrapper.text()).toBe('Powered by ChatOctave AI');
  });

  it('keeps the plain name where people answer', async () => {
    const wrapper = await mountBranding({});
    expect(wrapper.text()).toBe('Powered by ChatOctave');
  });
});
