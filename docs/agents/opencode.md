# OpenCode

Vibra reads OpenCode's session database and shows working, your turn, stalled and idle for OpenCode 2, and working, needs approval and idle for OpenCode 1; OpenCode publishes no session→process link, so its rows cannot be jumped to.

## What Vibra reads

`~/.local/share/opencode/opencode.db` (incl. DeepSeek)

Vibra opens the database read-only (`mode=ro`), runs one hard-coded `SELECT`
with an explicit column list, and never references the `account`/`credential`
tables. It never writes to the database — see [../privacy.md](../privacy.md).

OpenCode 2 keeps its sessions in the `session_v2` table and leaves OpenCode 1's
`session` table behind. Vibra reads `session_v2` when it exists, else `session`.

## States shown

- 🔵 **working** — can show. OpenCode 2: the latest run started after the last
  one ended (`time_busy` > `time_idle`, `.producing`). OpenCode 1: recent
  activity (`.unknown`; `StateEngine` treats recent `.unknown` as working).
- 🟠 **your turn** — OpenCode 2 only, from an `idle_outcome` of `succeeded` or
  `failed` (`.turnComplete`). The end of a subagent (`parent_id` is set) or of a
  `/btw` side thread (marked in `metadata`) is idle (`.settled`) instead.
  OpenCode 1 records no end of turn.
- 🔴 **needs approval** — OpenCode 1 only, from a non-empty `permission` column
  (`.permissionPrompt`). OpenCode 2 writes nothing to its session table when it
  asks, so that session reads as working, then stalled.
- 🟡 **stalled** — OpenCode 2 only, from `.producing` that went quiet past the
  stall threshold (`StateEngine`).
- ⚪️ **idle** — can show, from a run you stopped (`interrupted`), an archived
  session, or no recent activity (`.unknown`; `StateEngine`).

## Verified vs. unverified

The OpenCode 2 columns and their meaning come from its source at version 2.6.7.
The side thread marker comes from commit 7fafc0b, which is newer than 2.6.7, and
is behind OpenCode's experimental `side_threads` flag. None of its states has
been observed live.

| State | Status | Evidence |
|---|---|---|
| working | fixture-tested | `OpenCodeAdapterTests.openCode2RunsMapToEvents`; OpenCode 1: `OpenCodeAdapterTests.permissionColumnMapsToLastEvent` (NULL `permission` → `.unknown`), and `StateEngine` maps recent `.unknown` → working |
| your turn | fixture-tested | `OpenCodeAdapterTests.openCode2RunsMapToEvents` |
| needs approval | fixture-tested | `OpenCodeAdapterTests.permissionColumnMapsToLastEvent` (`permission` non-empty → `.permissionPrompt`); unverified live ([README@d40c4fb:547-549](https://github.com/silex-ai-lab/silex_vibra/blob/d40c4fb/README.md#L547-L549)) |
| stalled | fixture-tested | `LivePipelineTests.classificationUsesThePassedStallThreshold` (`SettingsAndPipelineTests.swift`) (`.producing` quiet → stalled) |
| idle | fixture-tested | `OpenCodeAdapterTests.openCode2RunsMapToEvents` (`interrupted`, archived), `OpenCodeAdapterTests.aSideThreadsEndIsNotYourTurn`; `StateEngine` maps quiet `.unknown` → idle |

## Limits

- **OpenCode 2 has no approval state here.** See needs approval above.
- **OpenCode 1 blocked-state detection is unverified.** The adapter does read the
  `permission` column and maps a non-empty value to `needs approval`, but that
  transition has not yet been observed live against a real approval prompt.

OpenCode publishes no link between its session and its process, so there is no
tab to jump to; its menu row reports state and tokens but does nothing when
clicked (see [../troubleshooting.md](../troubleshooting.md)).

## Check it yourself

From the cloned repo:

```sh
make probe
```

Or ask the installed app, filtered to OpenCode:

```sh
/Applications/Vibra.app/Contents/MacOS/Vibra --query --agent openCode
```
