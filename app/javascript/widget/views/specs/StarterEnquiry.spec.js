import { mount, flushPromises } from '@vue/test-utils';
import store from 'widget/store';
import { API } from 'widget/helpers/axios';
import { createMemoryHistory, createRouter } from 'vue-router';
import { plugin, defaultConfig } from '@formkit/vue';
import Home from '../Home.vue';
import PreChatForm from '../PreChatForm.vue';

vi.mock('widget/helpers/axios', () => ({
  API: { post: vi.fn(), get: vi.fn() },
}));
vi.mock('widget/api/websiteActivity', () => ({
  recordVisitAfterFirstMessage: vi.fn(),
}));

describe('Website conversation starter', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('lets a new visitor edit the starter before sending their enquiry', async () => {
    const title = 'Product availability';
    vi.stubGlobal('chatwootWebChannel', {
      conversationStarters: [{ id: 1, title }],
      preChatFormEnabled: true,
      preChatFormOptions: { pre_chat_fields: [] },
    });
    vi.stubGlobal('WOOT_WIDGET', { $root: { $i18n: { locale: 'en' } } });
    API.post.mockResolvedValue({ data: { messages: [{ id: 1 }] } });
    API.get.mockResolvedValue({ data: { id: 1 } });
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [
        { path: '/', component: Home },
        {
          path: '/messages',
          name: 'messages',
          component: { template: '<div />' },
        },
        { path: '/prechat-form', name: 'prechat-form', component: PreChatForm },
      ],
    });
    await router.push('/');
    const wrapper = mount(
      { template: '<router-view />' },
      {
        global: {
          plugins: [store, router, [plugin, defaultConfig]],
          stubs: { TeamAvailability: true, ArticleContainer: true },
          directives: { 'dompurify-html': {} },
        },
      }
    );

    await wrapper.get('button').trigger('click');
    await flushPromises();
    const field = wrapper.get('textarea');
    const enquiry = 'Is the blue model available for pickup?';
    expect.soft(field.element.value).toBe(title);
    await field.setValue(enquiry);
    await wrapper.get('form').trigger('submit');
    await vi.waitFor(() =>
      expect(router.currentRoute.value.name).toBe('messages')
    );
    expect(API.post).toHaveBeenCalledOnce();
    expect(API.post.mock.calls[0][1].message.content).toBe(enquiry);
    wrapper.unmount();
  });
});
