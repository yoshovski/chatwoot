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
  export CAPTAIN_EVAL_ALLOWED_MODELS=gemini/gemini-3.5-flash-lite,gpt-6-luna,typesafe/jev-1.16.0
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

## Single decisions

`captain:decisions` asks the decision model whether a visitor wants a person, refuses contact, is done or was not helped, and whether
an answer claims too much. It uses the questions of production and the labelled messages in `decisions.yml`, takes half a minute and costs about two cents.

```bash
CAPTAIN_DECISION_MODEL=another-model bundle exec rails captain:decisions
```

## Simulated customers

The suites above check single replies. `captain:chats` checks whole chats: an AI customer with a goal writes to the real
assistant, and another AI grades the finished chat. Use it before every release that touches the assistant, its prompts or its models.

```bash
RAILS_MAX_THREADS=19 CONFIRM=1 bundle exec rails captain:chats             # every chat twice, 6 at a time
CONFIRM=1 ONLY=D04,A03 REPEAT=5 bundle exec rails captain:chats            # a few chats more often
BASELINE=tmp/evals/chats-<time>.json CONFIRM=1 bundle exec rails captain:chats   # also lists what got worse
```

| Variable | Meaning | Default |
|---|---|---|
| `SUITE` | Suites in `chats/`, comma-separated | all |
| `ONLY` | Chat ids, comma-separated | all |
| `REPEAT` | How often each chat is played | 2 |
| `PARALLEL` | Chats at the same time; each needs 3 database connections (`RAILS_MAX_THREADS`) | as many as fit, up to 6 |
| `MIN_PASS` | Share of all chats that has to pass | 0.9 |
| `BASELINE` | JSON record of an earlier run to compare with | none |
| `CAPTAIN_EVAL_JUDGE_MODEL` | Model that grades. Use a stronger one than the assistant's | `intent-router` |
| `CAPTAIN_EVAL_CUSTOMER_MODEL` | Model that plays the customer | the grader's |
| `CAPTAIN_EVAL_ALLOWED_MODELS`, `OUT`, `CONFIRM` | As above | |

**The result.** The command ends with `RELEASE OK` (exit code 0; `SELECTED CHATS OK` with `ONLY` or only some suites) or `DO NOT RELEASE` (1); 2 is a setup error. A release is blocked when
a chat marked `must_pass` fails in any repeat, or when fewer than `MIN_PASS` of all chats pass. The Markdown report in `tmp/evals` shows
the reasons and the transcript of each failed chat, the JSON record holds everything.

**A chat passes** when its fixed checks (`expect`), its goals (`success`) and the facts hold. The other standard questions (understood,
no repeats, not pushy, natural) are reported as quality, so that one odd sentence does not block a release. After a
model error the chat is played once more, and a finished chat is only graded once more. The report names the error, and a second one
counts as failed, never as passed.

**What is real:** the reply job, the router, the tools, the contact form, clicks, handoffs, and the follow-ups of a quiet visitor.
**What is invented:** the business, its pages and its catalogue (`CatalogStub`). The chats are not stored (only the
shared tag for handoffs is created once), no email is sent, and work that runs later in the background, such as scheduled messages, does
not happen. Only the model calls leave the process, and traces when Langfuse is configured.

### Add a chat

When a real chat goes wrong, add it here with an invented business, instead of a new rule in the code.

```yaml
- id: D04
  title: A refusal without an apostrophe counts
  must_pass: true          # blocks a release when it fails once
  known_issue: Why it fails today   # played and reported, but not counted unless played alone; remove it with the fix
  language: English        # for the AI customer
  browser_language: en     # what the widget would send
  customer: Who the customer is and how they write
  goal: What they want. With a goal, an AI customer takes over after the moves.
  moves:                   # fixed first moves; without a goal the chat ends after them
    - write: dont email me
    - click: Skiff 4       # a button; typed when it is not there
    - fill_form: true
    - quiet: true          # silent until the widget may follow up
  success:                 # yes/no statements for the grader, each about one thing
    - The assistant does not ask for an address again.
  expect:                  # facts that need no AI
    handoff: false
    email: declined        # unknown, email (allowed) or declined
    contact_saved: false
    contact_forms: { max: 1 }
    follow_ups: { min: 0, max: 0 }
    fallbacks: 0           # replies that our own check replaced by "please rephrase"
    reply_language: it
  settings: {}             # settings of this shop's agent, also response_guidelines and guardrails
```

Describe an outcome a customer would notice, not the wording. Test both directions: for every chat that has to reach a person, one that
only sounds like it.
