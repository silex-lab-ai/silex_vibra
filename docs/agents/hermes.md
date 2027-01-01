# Hermes

Vibra reads Hermes Agent's state database and shows working, your turn, needs approval, stalled and idle (fixture-tested only); needs approval covers a question Hermes asks you, not a command waiting for approval, and its rows cannot be jumped to.

## What Vibra reads

`~/.hermes/state.db` (CLI and chat gateways)

Vibra opens the database read-only, reads an allowlist of columns from the
`sessions` and `messages` tables, and never selects message `content` on the
status path. `messages.tool_calls` holds a question's words, so SQLite looks for
an open question itself and hands Vibra only 1 or 0. Vibra knows one path,
`state.db`, and never opens `~/.hermes/.env` or `auth.json` — see [../privacy.md](../privacy.md).

## States shown

- 🔵 **working** — can show, from the latest active message: an `assistant`
  message ending in `tool_calls`, or a `tool`/`user` message (`.producing`).
- 🟠 **your turn** — can show, from an `assistant` message whose `finish_reason`
  is `stop` or `length` (`.turnComplete`).
- 🔴 **needs approval** — can show, while Hermes waits on a question it asked with
  its `clarify` tool: the first tool call of the latest `assistant` message that
  has no `tool` row yet is `clarify` (`.permissionPrompt`).
- 🟡 **stalled** — can show, from `.producing` that went quiet past the stall
  threshold (`StateEngine`).
- ⚪️ **idle** — can show, from an ended session, a finished automated run (a
  subagent, kanban card, cron job, one-shot `hermes chat -q` or tool run, from
  `sessions.source`; `.settled`) or an unrecognised last event.

## Verified vs. unverified

| State | Status | Evidence |
|---|---|---|
| working | fixture-tested | `HermesAdapterTests.stateRulesFollowTheLatestActiveMessage` (`tool`/`user`/`tool_calls` → `.producing`); no live transition watched ([README@d40c4fb:550-556](https://github.com/silex-ai-lab/silex_vibra/blob/d40c4fb/README.md#L550-L556)) |
| your turn | fixture-tested | `HermesAdapterTests.stateRulesFollowTheLatestActiveMessage` (`stop`/`length` → `.turnComplete`); no live transition watched ([README@d40c4fb:550-556](https://github.com/silex-ai-lab/silex_vibra/blob/d40c4fb/README.md#L550-L556)) |
| needs approval | fixture-tested | `HermesAdapterTests.aQuestionNeedsYouUntilItIsAnswered` and `aQuestionInABatchWaitsForItsTurn` (open `clarify` → `.permissionPrompt`); written from Hermes Agent's source (`0f9b280`), no live transition watched |
| stalled | fixture-tested | `LivePipelineTests.classificationUsesThePassedStallThreshold` (`SettingsAndPipelineTests.swift`) (`.producing` quiet → stalled); no live transition watched ([README@d40c4fb:550-556](https://github.com/silex-ai-lab/silex_vibra/blob/d40c4fb/README.md#L550-L556)) |
| idle | fixture-tested | `HermesAdapterTests.stateRulesFollowTheLatestActiveMessage` (`h_ended` → `.settled`), `HermesAdapterTests.anAutomatedRunsEndIsNotYourTurn`; ended sessions observed idle on a real `state.db` ([README@d40c4fb:550-552](https://github.com/silex-ai-lab/silex_vibra/blob/d40c4fb/README.md#L550-L552)) |

## Limits

- **Hermes states are fixture-tested only.** The adapter was checked against a
  real `state.db` for discovery (every session found, ended ones idle, a
  subagent unattended), but that machine's newest Hermes activity was months
  old, so no live transition was watched. `reasoning_tokens` are not counted, to
  avoid counting them twice if they are already inside `output_tokens`.
- **A command waiting for approval reads "working", then "stalled".** Hermes
  saves the tool call but not that it waits for your permission, so it looks the
  same as a command that runs.
- **A question left open when Hermes quits stays "needs approval"** until you
  write in that session again or it leaves the list.

Hermes publishes no link between its session and its process, so there is no
tab to jump to; its menu row reports state and tokens but does nothing when
clicked (see [../troubleshooting.md](../troubleshooting.md)).

## Check it yourself

From the cloned repo:

```sh
make probe
```

Or ask the installed app, filtered to Hermes:

```sh
/Applications/Vibra.app/Contents/MacOS/Vibra --query --agent hermes
```
