require 'rails_helper'

describe '/app/auth/signup', type: :request do
  def signup_config
    get '/app/auth/signup'
    JSON.parse(response.body.match(/window\.globalConfig = (.+)$/)[1])
  end

  it 'only publishes the name and duration of the active signup plan' do
    create(:billing_plan, name: 'Studio', signup_default: true, trial_days: 21)
    with_modified_env ENABLE_ACCOUNT_SIGNUP: 'true', TURNSTILE_SECRET_KEY: 'test' do
      expect(signup_config['SIGNUP_PLAN']).to eq('name' => 'Studio', 'trial_days' => 21)
    end
  end

  it 'omits the plan when signup is disabled' do
    create(:billing_plan, signup_default: true)
    with_modified_env ENABLE_ACCOUNT_SIGNUP: 'false' do
      expect(signup_config).not_to have_key('SIGNUP_PLAN')
    end
  end

  it 'does not substitute another active plan when the default is inactive' do
    create(:billing_plan, signup_default: true, active: false)
    create(:billing_plan, active: true)
    with_modified_env ENABLE_ACCOUNT_SIGNUP: 'true', TURNSTILE_SECRET_KEY: 'test' do
      expect(signup_config).not_to have_key('SIGNUP_PLAN')
    end
  end
end
