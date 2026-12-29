import { mount } from '@vue/test-utils';
import store from 'widget/store';
import ChatInputWrap from '../ChatInputWrap.vue';

describe('ChatInputWrap keyboard controls', () => {
  it('only submits the draft on unshifted Enter in the composer', async () => {
    const onSendMessage = vi.fn();
    const wrapper = mount(ChatInputWrap, {
      attachTo: document.body,
      props: { onSendMessage },
      global: {
        plugins: [store],
        mocks: { $t: key => key },
        directives: { onClickaway: {} },
      },
    });
    const close = document.body.appendChild(document.createElement('button'));
    const input = wrapper.get('textarea');
    const enter = (target, shiftKey = false) =>
      target.dispatchEvent(
        new KeyboardEvent('keypress', {
          key: 'Enter',
          keyCode: 13,
          bubbles: true,
          cancelable: true,
          shiftKey,
        })
      );

    try {
      await input.setValue('Draft');
      close.focus();
      expect(enter(close)).toBe(true);
      expect(onSendMessage).not.toHaveBeenCalled();

      input.element.focus();
      expect(enter(input.element, true)).toBe(true);
      expect(onSendMessage).not.toHaveBeenCalled();
      expect(enter(input.element)).toBe(false);
      expect(onSendMessage).toHaveBeenCalledExactlyOnceWith('Draft');
    } finally {
      close.remove();
      wrapper.unmount();
    }
  });
});
