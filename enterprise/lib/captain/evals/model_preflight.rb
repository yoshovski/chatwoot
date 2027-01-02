# Check requested aliases before inference. Only the gateway can attest to the billed model.
class Captain::Evals::ModelPreflight
  def self.for_case(suite_name, case_id)
    suite = Captain::Evals::Suite.load(suite_name)
    test_case = suite.cases(only: [case_id]).first
    raise Captain::Evals::Suite::Invalid, 'Unknown preflight case' unless test_case

    Captain::Evals::CaseRunner.new(suite: suite, test_case: test_case).run(preflight: true)
  end

  def initialize(assistant)
    @assistant = assistant
  end

  def perform
    # Reply suggestions bypass tiered routing and keep the regular assistant model.
    copilot = @assistant.agent_model
    routed = Captain::Assistant::TieredRoutingHelper.mode_for(@assistant.account_id) == 'on'
    routes = {
      router_model: ENV.fetch('CAPTAIN_INTENT_ROUTER_MODEL', 'intent-router'),
      direct_model: ENV.fetch('CAPTAIN_KNOWLEDGE_ANSWER_MODEL', 'knowledge-answer'),
      action_model: (ENV['CAPTAIN_ACTION_MODEL'].presence if routed) || copilot,
      copilot_model: copilot,
      decision_model: Captain::Assistant::DecisionModel.model
    }
    routes.each { |stage, model| self.class.check_model!(stage, model) unless model == 'off' }
    routes
  end

  def self.check_model!(stage, model)
    return unless ENV.key?('CAPTAIN_EVAL_ALLOWED_MODELS')

    allowed = ENV.fetch('CAPTAIN_EVAL_ALLOWED_MODELS').split(',').map(&:strip).reject(&:empty?)
    return if allowed.include?(model)

    raise Captain::Evals::Run::SetupError, "Evaluation model outside the allowed set for #{stage}"
  end
end
