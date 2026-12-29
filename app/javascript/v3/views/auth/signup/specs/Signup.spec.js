import { mount } from '@vue/test-utils';
import { withFullI18n } from 'test-i18n';
import Signup from '../Index.vue';

const i18n = withFullI18n();

const route = { query: {} };
vi.mock('vue-router', () => ({ useRoute: () => route }));

const render = query => {
  route.query = query;
  return mount(Signup, {
    global: {
      stubs: {
        AuthLayout: {
          props: ['title'],
          template: '<div>{{ title }}<slot name="beforeTitle" /></div>',
        },
        Icon: true,
        RouterLink: true,
      },
    },
  }).text();
};

describe('Signup trial', () => {
  beforeEach(() => {
    vi.stubGlobal('globalConfig', {
      SIGNUP_PLAN: { name: 'Studio', trial_days: 21 },
    });
  });

  afterEach(() => {
    vi.unstubAllGlobals();
    i18n.global.locale.value = 'en';
  });

  it('uses the configured name and days for a matching or omitted plan', () => {
    expect(render({ plan: 'studio' })).toContain(
      'Studio trial · 21 days · no card'
    );
    expect(render({})).toContain('Studio trial · 21 days · no card');
  });

  it('localizes the duration for a one-day offer', () => {
    i18n.global.locale.value = 'es';
    window.globalConfig.SIGNUP_PLAN.trial_days = 1;
    expect(render({})).toContain('Prueba de Studio · 1 día · sin tarjeta');
  });

  it('shows the configured trial length in Italian', () => {
    i18n.global.locale.value = 'it';
    expect(render({ plan: 'studio' })).toContain(
      'Prova di Studio · 21 giorni · senza carta di credito'
    );
  });

  it.each(
    i18n.global.availableLocales.filter(locale =>
      i18n.global.te('REGISTER.PLAN_TRIAL', locale)
    )
  )('interpolates the trial duration in %s', locale => {
    [7, 21].forEach(count => {
      const badge = i18n.global.t(
        'REGISTER.PLAN_TRIAL',
        { plan: 'Studio', count },
        { locale }
      );
      expect(badge).toContain(String(count));
    });
  });

  it('does not promise a trial for another plan or an ambiguous query', () => {
    expect(render({ plan: 'other' })).toBe('Create account');
    expect(render({ plan: ['studio', 'other'] })).toBe('Create account');
  });

  it('keeps signup available without a trial offer', () => {
    vi.stubGlobal('globalConfig', {});
    expect(render({})).toBe('Create account');
  });
});
