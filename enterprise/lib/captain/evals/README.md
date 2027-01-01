# Reply evals

`captain:eval` runs invented conversations through the real reply pipeline (router, direct route or action agent,
composer) with the real models through LiteLLM and checks every reply with deterministic rules. Specs stub the LLM,
so they can't see what the model writes; this is the check that does.

The JSON record distinguishes the classifier's route from the final handler and agent for each successful repeat.
Use a check such as `{ handler: faq_kb }` to catch a fallback even when the classifier chose knowledge.
Only public greeting bubbles count as early welcomes. Review quantities, conditions and sources alongside automated checks.

The report header names the action model resolved for the eval account (`CAPTAIN_ACTION_MODEL` while routing is
on, else `Llm::FeatureRouter`, so `CAPTAIN_DEFAULT_ASSISTANT_MODEL` and account settings apply) and whether reply
schema v2 was on. On the widget the router's early welcome is part of the observed reply, as its first message.

`reply_basics` covers single replies. `conversation_flow` covers what happens inside a conversation: repeated greetings, goodbyes,
needs without a product name, the page on screen, earlier cards, objections, choices and fixes that did not help. Run both with
`JUDGE=1`, and with `CAPTAIN_REPLY_SCHEMA_V2=on` for the follow-up checks.

A run writes nothing: each case builds its account, inbox, agent, contact and conversation inside one transaction that
is rolled back, jobs go to the ActiveJob test adapter, and knowledge searches are answered from the suite's fixture
documents instead of Dify. Only the LLM calls leave the process.

## Check a sandbox route without inference

In an isolated test process, source the reviewed alias settings and run
`bundle exec rails captain:eval_preflight`. This builds the selected synthetic case in a rollback transaction.
The test-only task prints requested model names and makes no inference requests. Copilot bypasses tiered routing,
so setting only the action model leaves it on the assistant default. The optional comma-separated
`CAPTAIN_EVAL_ALLOWED_MODELS` checks the effective aliases before a case runs, including account overrides.
When present, an empty list blocks every route. The normal evaluation also checks an enabled judge.

The example below is scoped to the subshell. It leaves service defaults untouched.

```bash
(
  export RAILS_ENV=test
  export CAPTAIN_INTENT_ROUTER_MODEL=gemini/gemini-3.5-flash-lite
  export CAPTAIN_KNOWLEDGE_ANSWER_MODEL=gemini/gemini-3.5-flash-lite
  export CAPTAIN_ACTION_MODEL=gpt-6-luna CAPTAIN_DEFAULT_ASSISTANT_MODEL=gpt-6-luna
  export CAPTAIN_EVAL_ALLOWED_MODELS=gemini/gemini-3.5-flash-lite,gpt-6-luna
  bundle exec rails captain:eval_preflight
)
```

A matching alias cannot establish provider identity, permitted fallbacks or a hard spending limit.
Verify those in the relay and obtain an approved budget before running metered cases.

## When to run it

Before releasing a change to a prompt, the response schema, routing or the reply composer. Attach the Markdown report
to the PR or release (the PR template asks for it). Never in CI: it costs credits and needs the LiteLLM key.

## Run it on lab

Deploy the candidate image to lab first, then on lab:

```bash
./deploy.sh status   # the live colour
docker exec -it chatwoot-<live colour>-rails-1 bundle exec rails captain:eval SUITE=reply_basics REPEAT=3 CONFIRM=1
docker cp chatwoot-<live colour>-rails-1:/app/tmp/evals ./evals
```

## Run it locally

Needs Postgres, Redis and the Captain LLM settings (`CAPTAIN_OPEN_AI_API_KEY` and `CAPTAIN_OPEN_AI_ENDPOINT` in
installation config, pointing at LiteLLM). Models come from `CAPTAIN_INTENT_ROUTER_MODEL`,
`CAPTAIN_KNOWLEDGE_ANSWER_MODEL` and `CAPTAIN_ACTION_MODEL`, as in production.

```bash
bundle exec rails captain:eval SUITE=reply_basics ONLY=R01,R04 REPEAT=1
```

| Variable | Default | |
|---|---|---|
| `SUITE` | `reply_basics` | a name in `suites/` or a path to a YAML file |
| `REPEAT` | `3` | runs per case; a case passes only when every run passes |
| `ONLY` | all | comma-separated case ids |
| `OUT` | `tmp/evals` | where the `.md` report and `.json` run record go |
| `JUDGE` | off | `1` lets a cheap model grade the `judge` rubrics; without it they are skipped |
| `CONFIRM` | off | required when a run needs more than 100 LLM calls |
| `IMAGE_TAG` | the commit | the revision the report names; without it the image's commit (`/app/.git_sha`) |

Exit code 0 when every case passes, 1 when one fails, 2 on a setup error. Routing is forced on for the run
(`CAPTAIN_INTENT_ROUTING_MODE=on`, no account filter) unless a case sets `routing: off`.

## Cost

About 2–3 LLM calls per case and repeat (router, answer, sometimes a retry or a tool turn); the task prints an estimate
first and each case's actual count. `reply_basics` with `REPEAT=3` is up to about 126 calls, so it needs `CONFIRM=1`.
Most calls go to the router and direct-answer models (Gemini Flash-Lite class); only action-agent cases (lead capture,
handoff, scenarios, unknown routes) use the larger action model. Check LiteLLM spend for the exact cost of a run.

## Adding a case

Cases live in `suites/*.yml`. Use invented businesses only (no client names, URLs or transcripts).

```yaml
- id: R15
  title: Short description shown in the report
  settings: { limits: [{ cannot: issue refunds, offer: handoff }] }   # merchant content only; merged over `defaults`
  history: [{ role: user, content: ... }, { role: assistant, content: ... }]   # earlier turns, optional
  channel: email            # default web widget
  campaign: Opener text     # the conversation started with this campaign message
  page: { url:, title: }    # the page the visitor has open; a knowledge url gives the agent that page's facts
  scenarios: [{ title:, description:, instruction: }]
  waiting: true             # handed to a colleague who has not answered yet, and the visitor's email is unknown
  locale: de
  message: The customer's message
  expect:
    route: faq_kb           # smalltalk, faq_kb, action_agent or business_overview
    checks: [welcome_once, { bubbles: { min: 1, max: 2 } }]
```

Checks (`checks.rb`): `welcome_once`, `starts_with_greeting`, `greeting_first` (the greeting is the first message and
appears once), `no_repeated_sentences`, `no_empty_bubbles`, `bubbles`, `question_bubble`, `min_questions` and `max_questions` (question
sentences in the whole reply), `no_click_paths`, `links_from_knowledge`, `contains_video`, `mentions_all` (a list of terms the reply
names), `language`, `handoff`, `route`, `max_chars`, `if_quiet` (true: the model wrote a follow-up for a quiet
visitor; false: it decided to stay silent; means something only with `CAPTAIN_REPLY_SCHEMA_V2=on`), `if_quiet_wait` (a list of waits the
follow-up may have: shorter, usual or longer), `contact_form` (whether the form for name and email returns below
the reply, in cases with `waiting: true`), `judge` (a rubric, graded only with `JUDGE=1`; the judge also reads the follow-up) and `any_of` (a list
of checks, one of which must pass). The suite's SHA-256 in the report names exactly which
cases ran.
