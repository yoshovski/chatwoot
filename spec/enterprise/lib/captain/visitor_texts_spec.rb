require 'rails_helper'

# Texts a visitor can read must exist in every language an account can choose: a chat that switches to English for one
# button looks broken. The specs check that a text is there, not that it is translated.
RSpec.describe 'Visitor texts in every language' do # rubocop:disable RSpec/DescribeClass
  def flatten(tree, path = nil)
    tree.each_with_object({}) do |(key, value), result|
      name = [path, key].compact.join('.')
      value.is_a?(Hash) ? result.merge!(flatten(value, name)) : result[name] = value
    end
  end

  def widget(locale) = flatten(JSON.parse(Rails.root.join("app/javascript/widget/i18n/locale/#{locale}.json").read))

  let(:locales) { I18n.available_locales.map(&:to_s) - ['en'] }
  let(:server_keys) do
    order_texts = %w[captain.order_card captain.order_status].flat_map { |group| flatten(I18n.t(group, locale: :en), group).keys }
    [*Captain::LocalizedMessages::SYSTEM_COPY_KEYS, 'conversations.captain.automation_paused', 'captain.leads.question_limit_reply',
     *order_texts.reject { |key| key.include?('more_items') }]
  end

  it 'has every widget text' do
    missing = locales.index_with { |locale| widget('en').keys - widget(locale).compact_blank.keys }.compact_blank

    expect(missing).to eq({})
  end

  it 'has every server text' do
    missing = locales.index_with do |locale|
      server_keys.reject { |key| I18n.t(key, locale: locale, fallback: false, default: nil, skip_interpolation: true).present? }
    end

    expect(missing.compact_blank).to eq({})
  end

  it 'keeps the placeholders of every text' do
    # Languages differ in the number of plural forms, so each placeholder counts once.
    placeholders = ->(text) { text.to_s.scan(/%\{\w+\}|\{\w+\}/).uniq.sort }
    server = ->(locale) { server_keys.index_with { |key| I18n.t(key, locale: locale, skip_interpolation: true) } }
    english = server.call('en').merge(widget('en')).transform_values(&placeholders)
    broken = locales.flat_map do |locale|
      texts = server.call(locale).merge(widget(locale))
      english.reject { |key, expected| placeholders.call(texts[key]) == expected }.keys.map { |key| "#{locale} #{key}" }
    end

    expect(broken).to eq([])
  end

  it 'defines every fork text once, because a second copy silently wins' do
    repeated = lambda do |node|
      keys = node.is_a?(Psych::Nodes::Mapping) ? node.children.each_slice(2).map { |key, _| key.value } : []
      keys.tally.select { |_, count| count > 1 }.keys + (node.children || []).flat_map(&repeated)
    end
    files = Rails.root.glob('config/locales/zz_fork.*.yml')

    expect(files.index_with { |file| repeated.call(Psych.parse_file(file.to_s)) }.compact_blank).to eq({})
  end

  it 'counts items without falling back to English' do
    counts = [1, 2, 5, 11, 21, 101]
    texts = locales.product(counts).map { |locale, count| I18n.t('captain.order_card.more_items', count: count, locale: locale, fallback: false) }

    expect(texts).to all(match(/\d/))
  end

  it 'writes dates without month names, which exist only in English' do
    keys = %w[captain.order_card.date_format captain.order_card.arrival_date_format]
    formats = locales.product(keys).map { |locale, key| I18n.t(key, locale: locale, fallback: false) }

    expect(formats).to all(match(/%-?d/))
    expect(formats.join).not_to match(/%[abBA]/)
  end
end
