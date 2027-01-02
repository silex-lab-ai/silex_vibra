# Codex

Vibra reads Codex rollout logs and shows working, needs approval, your turn, stalled and idle from the menu bar; clicking a session jumps to its terminal tab, or brings the hosting app (Codex desktop app, VS Code, Cursor) forward.

## What Vibra reads

`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` (CLI, `codex exec`, desktop app, IDE extension)

Vibra is a passive, read-only reader. It reads `session_meta` (id, cwd, model,
originator), `token_usage_record` (cumulative `thread_token_usage`), the
`event_msg` payload that carries the end-of-turn signal, and the name and call
id of tool calls, to see an open question. **History…**
additionally reads the questions you typed, on demand and only while its
window is open — see [../features.md](../features.md). It never writes to
these files — see [../privacy.md](../privacy.md).

## States shown

- 🔵 **working** — can show, from an `event_msg` payload of `task_started` or
  `item_completed` (`.producing`).
- 🟠 **your turn** — can show, from an `event_msg` payload of `task_complete`
  (`.turnComplete`). Only for a turn a human started. A turn whose
  `task_started.turn_attribution.turn_trigger` starts with `automation` (a
  Codex app scheduled task), or whose prompt opens with `Dispatch <id>:` (a
  fleet planner's dispatch), ends idle (`.settled`). Also from a `turn_aborted`
  that Codex caused itself: it carries an `error`, or its reason is
  `budget_limited`.
- 🔴 **needs approval** — can show, while a `request_user_input` call waits for
  your answer (`.permissionPrompt`). Codex offers that tool in Plan mode. It does
  not record a permission prompt, so a session waiting for permission reads as
  working, then stalled.
- 🟡 **stalled** — can show, from `.producing` that went quiet past the stall
  threshold (`StateEngine`).
- ⚪️ **idle** — can show, from a `your turn` that decayed (older than the
  attention decay), an unrecognised last event, or a `turn_aborted` you caused.
  A settings or goal change between turns does not count as work.

## Verified vs. unverified

| State | Status | Evidence |
|---|---|---|
| working | observed live | [docs/STATUS.md@d40c4fb:263-264](https://github.com/silex-ai-lab/silex_vibra/blob/d40c4fb/docs/STATUS.md#L263-L264) ("`working` at t+2s"); `CodexAdapterTests.trailingItemCompletedMeansStillProducing` |
| your turn | observed live | [docs/STATUS.md@d40c4fb:263-264](https://github.com/silex-ai-lab/silex_vibra/blob/d40c4fb/docs/STATUS.md#L263-L264) ("`awaitingInput` at t+4s"); `CodexAdapterTests.trailingTaskCompleteMeansTurnIsOver` |
| needs approval | fixture-tested | `CodexAdapterTests.aQuestionNeedsYouUntilItIsAnswered`; the record's shape is from Codex's source, not from a live run |
| stalled | fixture-tested | `LivePipelineTests.classificationUsesThePassedStallThreshold` (`SettingsAndPipelineTests.swift`) (`.producing` quiet → stalled) |
| idle | observed live | 2026-11-12: a scheduled automation run and two fleet seats that finished dispatches read idle; `CodexAdapterTests.scheduledAutomationRunEndsSettled`, `CodexAdapterTests.fleetDispatchEndsSettled` |
| idle (stopped turn) | fixture-tested | `CodexAdapterTests.aTurnYouStoppedEndsSettled`; the record's shape is from Codex's source, not from a live run |
| idle (decayed) | not observed | reachable from a decayed turn or an unrecognised event (`StateEngine`); no live observation and no test |

## Limits

- **Permission prompts do not show.** See needs approval above.
- **A question asked from Codex's code mode does not show.** Codex does not
  record tool calls made inside a script one by one.
- **Closing Codex with a question open can leave it at needs approval** until the
  session starts another turn or leaves the activity window.

See
[../troubleshooting.md](../troubleshooting.md) for the limitations that apply to
every agent (notifications, terminal jump-back, history coverage — including a
note that a Codex version writing prompts only as `event_msg` would show no
history).

## Check it yourself

From the cloned repo:

```sh
make probe
```

Or ask the installed app, filtered to Codex:

```sh
/Applications/Vibra.app/Contents/MacOS/Vibra --query --agent codex
```
