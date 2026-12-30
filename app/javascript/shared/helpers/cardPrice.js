// Product cards carry "5189.00 USD — Compact Mapping Drone" as one text, which also reads well where no card is drawn.
const PRICE = /^(\d+(?:\.\d+)?) ([A-Z]{3})(?: — ([\s\S]+))?$/;

const formatPrice = (amount, currency, locale) => {
  try {
    return new Intl.NumberFormat(locale.replaceAll('_', '-'), {
      style: 'currency',
      currency,
      trailingZeroDisplay: 'stripIfInteger',
    }).format(Number(amount));
  } catch {
    return `${amount} ${currency}`;
  }
};

export const splitPrice = (description, locale = 'en') => {
  const match = (description || '').match(PRICE);
  if (!match) return { price: '', text: description || '' };

  const [, amount, currency, text = ''] = match;
  return { price: formatPrice(amount, currency, locale), text };
};
