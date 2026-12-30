import { mount } from '@vue/test-utils';
import ChatCard from '../ChatCard.vue';
import { splitPrice } from 'shared/helpers/cardPrice';

vi.mock('vue-i18n', () => ({ useI18n: () => ({ locale: { value: 'en' } }) }));

describe('splitPrice', () => {
  it('takes the price out of the text and writes it in the language of the chat', () => {
    expect(splitPrice('5189.00 USD — Compact Mapping Drone', 'en')).toEqual({
      price: '$5,189',
      text: 'Compact Mapping Drone',
    });
    expect(splitPrice('49.90 EUR', 'pt_BR').price).toContain('49,90');
  });

  it('leaves a text without a leading price alone', () => {
    const status = 'Paid\nArrives 5 January';
    expect(splitPrice(status, 'en')).toEqual({ price: '', text: status });
    expect(splitPrice('', 'en')).toEqual({ price: '', text: '' });
    expect(splitPrice('12.00 XX1 — odd', 'en').price).toBe('');
  });
});

describe('ChatCard', () => {
  it('keeps price and actions together at the bottom, outside the text', () => {
    const wrapper = mount(ChatCard, {
      props: {
        title: 'Ridge 2 tent',
        description: '189.00 EUR — Light tent for two',
        mediaUrl: 'https://img.test/1.png',
        actions: [{ id: 1, type: 'link', text: 'View product', uri: '#' }],
      },
      global: { stubs: { CardButton: { template: '<a>View product</a>' } } },
    });

    const footer = wrapper.find('[data-testid="card-footer"]');
    expect(footer.text()).toContain('€189');
    expect(footer.text()).toContain('View product');
    expect(footer.classes()).toContain('mt-auto');
    // .chat-bubble would turn the card into an inline block and undo the alignment.
    expect(wrapper.classes()).not.toContain('chat-bubble');
    expect(wrapper.find('img').attributes('alt')).toBe('Ridge 2 tent');
  });
});
