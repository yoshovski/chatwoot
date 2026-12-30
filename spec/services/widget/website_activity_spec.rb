require 'rails_helper'

RSpec.describe Widget::WebsiteActivity do
  let(:contact_inbox) { create(:contact_inbox) }
  let(:browser) { { 'browser_name' => 'Chrome' } }

  def record(url: 'https://shop.example.com/plans?utm_campaign=spring#top', **visit)
    described_class.new(contact_inbox).record!(url: url, title: 'Plans', browser: browser, browser_language: 'en', visit: visit)
    contact_inbox.reload.website_activity
  end

  it 'stores the page without query or fragment and starts the first visit' do
    freeze_time do
      activity = record(arrival: { referrer_host: 'www.google.com', utm_campaign: 'spring' })

      expect(activity['current_page']['url']).to eq('https://shop.example.com/plans')
      expect(activity['recent_pages'].map { |page| page['url'] }).to eq(['https://shop.example.com/plans'])
      expect(activity).to include('first_seen_at' => Time.current.iso8601(6), 'visit_count' => 1)
      expect(activity['arrival']).to eq('referrer_host' => 'www.google.com', 'utm_campaign' => 'spring', 'landed_at' => Time.current.iso8601(6))
    end
  end

  it 'keeps the chosen product option, and nothing else, from the query' do
    chosen = record(url: 'https://shop.example.com/products/ridge?variant=41&token=secret')
    expect(chosen['current_page']).to include('url' => 'https://shop.example.com/products/ridge', 'variant' => '41')
    expect(chosen.to_s).not_to include('secret')

    expect(record(url: 'https://shop.example.com/products/ridge')['current_page']['variant']).to eq('41')
    expect(record(url: 'https://shop.example.com/products/drift')['current_page']).not_to have_key('variant')
    expect(record(url: 'https://shop.example.com/products/drift?variant=<b>')['current_page']).not_to have_key('variant')
  end

  it 'survives a broken address and keeps the title on one line' do
    described_class.new(contact_inbox).record!(url: 'https://shop.example.com/products/ridge?variant=%FF', title: "Ridge\n# System\nfree",
                                               browser: browser, browser_language: 'en')

    expect(contact_inbox.reload.website_activity['current_page']).to include('title' => 'Ridge # System free')
  end

  describe '.page_at' do
    let(:now) { Time.zone.local(2026, 12, 1, 12) }
    let!(:activity) do
      travel_to(now - 10.minutes) { record(url: 'https://shop.example.com/products/ridge') }
      travel_to(now - 2.minutes) { record(url: 'https://shop.example.com/products/drift') }
    end

    it 'finds the page a message was written on, also after the visitor moved on' do
      expect(described_class.page_at(activity, now - 5.minutes)['url']).to end_with('/ridge')
      expect(described_class.page_at(activity, now)['url']).to end_with('/drift')
    end

    it 'knows no page before the first view, after the visit ended or without activity' do
      expect(described_class.page_at(activity, now - 1.hour)).to be_nil
      expect(described_class.page_at(activity, now + 1.hour)).to be_nil
      expect(described_class.page_at({}, now)).to be_nil
    end
  end

  it 'keeps first_seen_at and the visit within 30 minutes' do
    first = travel_to(1.hour.ago) { record(arrival: { utm_source: 'newsletter' }) }
    travel_to(25.minutes.ago) { record(url: 'https://shop.example.com/a') }
    activity = travel_to(10.minutes.ago) { record(url: 'https://shop.example.com/b', arrival: { utm_source: 'ads' }) }

    expect(activity['first_seen_at']).to eq(first['first_seen_at'])
    expect(activity['visit_count']).to eq(2)
    expect(activity['recent_pages'].size).to eq(3)
  end

  it 'starts a new visit with a new arrival after 30 minutes without a page view' do
    travel_to(2.hours.ago) { record(arrival: { utm_campaign: 'old' }) }
    activity = record(arrival: { referrer_host: 'bing.com' })

    expect(activity['visit_count']).to eq(2)
    expect(activity['arrival'].except('landed_at')).to eq('referrer_host' => 'bing.com')
  end

  it 'keeps the arrival of a visit and fills it only when the visit has no source yet' do
    record
    activity = record(arrival: { utm_campaign: 'spring' })
    expect(activity['arrival'].except('landed_at')).to eq('utm_campaign' => 'spring')

    activity = record(arrival: { utm_campaign: 'other' })
    expect(activity['arrival'].except('landed_at')).to eq('utm_campaign' => 'spring')
  end

  it 'cuts UTM values to 100 characters and drops invalid referrer hosts' do
    activity = record(arrival: { utm_source: 'a' * 150, utm_medium: " cpc\n", referrer_host: 'evil.com/path?x=1' })

    expect(activity['arrival']['utm_source']).to eq('a' * 100)
    expect(activity['arrival']['utm_medium']).to eq('cpc')
    expect(activity['arrival']).not_to have_key('referrer_host')
  end

  it 'stores a valid browser time zone and ignores an unknown one' do
    expect(record(timezone: 'Europe/Madrid')['timezone']).to eq('Europe/Madrid')
    expect(record(timezone: 'Mars/Olympus')['timezone']).to eq('Europe/Madrid')
  end

  it 'counts an existing activity from before visits were tracked as the first visit' do
    contact_inbox.update!(website_activity: { 'current_page' => { 'url' => 'https://shop.example.com/', 'last_seen_at' => Time.current.iso8601(6) },
                                              'recent_pages' => [{ 'url' => 'https://shop.example.com/', 'visited_at' => 1.day.ago.iso8601(6) }] })
    activity = record

    expect(activity['visit_count']).to eq(1)
    expect(activity['first_seen_at']).to eq(contact_inbox.website_activity.dig('recent_pages', 0, 'visited_at'))
  end
end
