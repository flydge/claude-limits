# Installing claude-limits (instructions for AI agents)

The user gave you this repository to install. Do the whole install yourself: the
user is not expected to read this file or run anything by hand. Report back in a
few lines at the end.

## What gets installed (macOS only)

- `~/.claude/statusline-limits.sh` and a `statusLine` entry in `~/.claude/settings.json`:
  5-hour and weekly limit bars in the terminal Claude Code status line.
- `~/Applications/ClaudeLimits.app` with a user LaunchAgent `com.flydge.claude-limits`:
  two rings in the macOS menu bar, started at login, beside them memory and disk rings, and a bell
  with the number of Claude app sessions waiting on the user (blue with the number at work when none
  waits); its menu lists the waiting sessions, then those at work.
- The Claude Code plugin `limit-rings@flydge` from the marketplace `flydge/claude-limits`:
  one row of rings above the prompt in the Claude desktop app's Code tab, and above it two columns
  with the other sessions at work and those waiting on the user, each title a link that opens it.

Nothing makes network calls or reads credentials; all three read the limits Claude Code
itself reports, and the bell reads the titles the Claude app keeps for its sessions. The limits
need a Claude Pro or Max subscription to show numbers.

## Steps

1. Get or update the repository and run the installer, in one command:

   ```bash
   git -C ~/claude-limits pull --ff-only 2>/dev/null || git clone https://github.com/flydge/claude-limits.git ~/claude-limits; ~/claude-limits/install.sh
   ```
2. Act on the installer's exit code:

   | Exit | Meaning | What you do |
   |---|---|---|
   | 0 | installed | go to step 3 |
   | 1 | a step failed | read the `fail` lines, fix what they name, rerun |
   | 2 | missing requirement or not macOS | the `fail` line gives the fix (`brew install jq`, `xcode-select --install`); run it if you can, else tell the user, then rerun |
   | 3 | the user already has another `statusLine` | nothing was changed. Ask the user whether to replace it (it is backed up beside `settings.json`). If yes: `~/claude-limits/install.sh --force-statusline`. If no: `~/claude-limits/install.sh --no-statusline` installs the menu bar and desktop parts and keeps theirs |

   The script is idempotent: rerunning it is always safe and changes only what is out of date.
   Every line on stdout is `ok|skip|fail <step>: <detail>`, and the last line is
   `done`, `incomplete` or `conflict`.
3. Run `~/claude-limits/install.sh check`. Exit 0 means every part is in place. A
   `skip data` line is normal right after installing: readings appear after the next
   Claude response. After `--no-statusline` (or `--no-menubar`, `--no-mod`), `check`
   reports the parts you left out as `fail`; that is expected.
4. Tell the user, in their language:
   - the menu bar rings are running now;
   - the terminal status line shows after the next response in a new `claude` session;
   - the desktop app shows the rings above the prompt in a new Code session, after its
     first response;
   - `~/claude-limits/install.sh uninstall` removes everything.

## Options

Install everything unless the user asked for less. Map their words to flags:

| The user wants | Flags |
|---|---|
| everything (default) | none |
| only the terminal status line | `--no-menubar --no-mod` |
| no menu bar icon | `--no-menubar` |
| only the desktop app rings | `--no-statusline --no-menubar` |
| to keep their own status line | `--no-statusline` |
| to replace their status line (after you asked) | `--force-statusline` |
| a language other than the system's ("in Russian", "по-английски") | `--lang ru` or `--lang en` |
| the system language again | `--lang auto` |

Use `--no-menubar` too when `swiftc` is missing and Command Line Tools cannot be installed.

## Do not

- Do not edit `~/.claude/settings.json` by hand: the script merges, backs up and checks it.
- Do not use `sudo`; everything installs into the user's home folder.
- Do not replace someone else's `statusLine` without the user's yes.

## Updating and removing

- Update: `git -C ~/claude-limits pull --ff-only && ~/claude-limits/install.sh`
- Remove: `~/claude-limits/install.sh uninstall`

## Working on the code

How the parts fit:

```
Claude Code (terminal) --stdin JSON--> statusline/statusline-limits.sh --> status line
Claude app (Code tab)  --$.session---> mod/limit-rings               --> rings above the prompt
                both write ~/.claude/limits.json --> menubar/ (ClaudeLimits.app) --> menu bar rings
ClaudeLimits.app --every 5 s--> ~/.claude/system.json --> mod/limit-rings --> CPU, GPU, memory and disk row
mod/limit-rings (each session) --> ~/.claude/attention/<id>.json --> ClaudeLimits.app --> bell
ClaudeLimits.app --every 2 s--> ~/.claude/attention.json --> mod/limit-rings --> working and waiting columns
```

- The memory and disk item (`SystemCore.swift` logic, `SystemProbe.swift` kernel reads, `SystemItem.swift`
  menu) reads local kernel stats only: `host_statistics64`, `vm.swapusage`,
  `kern.memorystatus_vm_pressure_level`, the boot volume's capacity and `proc_pid_rusage` footprints of
  the user's own processes. Its levels: memory is the worse of pressure (warn/critical) and swap
  (≥ 25 % / ≥ 50 % of RAM); disk is orange below 50 GB free, red below 20 GB. One notification per fall
  into red, at most every 30 min per ring. Every 5 s it writes `~/.claude/system.json` (`systemJSON` in
  `SystemCore.swift`: `updated_at`, `memory`, `disk` with their `level`s, `top` apps); the mod
  (`hooks/system.ts`) only reads that file, so open sessions spawn nothing, and runs
  `ClaudeLimits --system-json` itself only when the file is missing or older than 30 s, in desktop
  sessions only. The levels are computed in Swift alone; the mod draws what the file says.
- The bell (`AttentionCore.swift` logic, `AttentionItem.swift` menu and file reads; spec in
  `docs/specs/001-attention-bell.md`). The mod (`hooks/attention.ts`) writes its session's state to
  `~/.claude/attention/<session id>.json` (`session_id`, `state`: `working|permission|question|decision|done|ended`,
  `since` epoch s), only when it changes: `classic.PermissionRequest` is `permission` (`question` for
  `AskUserQuestion` and `ExitPlanMode`, and while a session offered with `initiation: "offer"` waits), the
  waiting tool call ending is `working`, a main-loop turn's end is `decision` when the turn's next-step box
  (`mcp__ccd_turn__wrap_up`) had an `ask`, `actions` or `blocked`, or it proposed a task card
  (`start_session` with `own_initiative`; `asksOf`), else `done`; a turn the person stopped is `ended` (0.7.4: it used to stay `working`); an allowed call that starts (`tool.run`) ends its `permission`, so a long approved command is work; and `working` while the main loop's `classic.Stop` listed `background_tasks` of a kind that wakes the session (`workInFlight`: `subagent`, `shell`, `workflow`, `MCP task`; the next main turn, woken by that work, clears it). Every other kind is ignored: a watched artifact is a `monitor` that runs as long as the session does, and counting it held every turn at work (0.6.1); a `teammate` stays `running` while idle, which the hook does not show, `session.end` is `ended` (the app deletes that file: the mod API cannot), except that a `decision` or `done` outlives an app quit or restart and only `/clear` ends it (0.7.2), also when the process that quits had only opened the session (0.7.4); a Claude app session with no state file whose last turn the app marks `blocked` (closed under 24 h, not archived) is listed as a `decision` anyway, and Antigravity's `working` sessions show only while Antigravity runs. The app
  reads those and, read-only, the Claude app's session files (`~/Library/Application Support/Claude/
  claude-code-sessions/*/*/local_*.json`: `sessionId`, `cliSessionId`, `title`, `isArchived`,
  `lastFocusedAt`), keeps waiting sessions the app knows and has not archived (terminal sessions drop
  out), hides a `done` opened after it finished or on screen in a frontmost Claude app (then remembered in
  `~/.claude/attention-seen.json`, since the app stamps `lastFocusedAt` only on opening and a turn watched to its end would come back on a switch), puts a red `permission`
  first, then the shortest wait first whatever its kind (`waitingOrder`, 22.12.2026), and every 2 s writes `~/.claude/attention.json` (`attentionJSON`:
  `updated_at`, `sessions` with `id`, `cli_id`, `title`, `state`, `since`, `link`). After the waiting ones the
  file lists the sessions at work (`workingSessions`, state `working`, the shortest at work first, timed from the app's `turnOpenAt`): known to the
  app, not archived, and dropped once neither the state file nor the app's `lastActivityAt` moved for 2 h
  (`workingStaleAfter`: a session that died mid-turn). `effectiveState` corrects the mod's state by the app's file: a `decision`
  holds for as long as the app's `standingAsk` does (7 days), a proposed task card goes once its session is opened, a decision read from
  `blocked` lasts 24 h, a prompt or work whose turn closed or was cut short (`lastTurnStopped`, `lastTurnCutShort`) is dropped, and
  background work shows for 30 min after the turn closed. They never count in the bell's number while one waits or in its
  reminders; the bell's menu lists them under their own heading, and with none waiting the bell turns blue with their number (0.7.0). A link is
  `claude://claude.ai/epitaxy/<local_ id>`, or `antigravity://open/<id>` for an Antigravity session (its hook writes `since` when the state began and `updated_at` on every event; silent for 15 min it leaves work), which the bell and the band (0.7.3) both list and open by opening Antigravity and writing `seen_at` into its state file; nothing else is opened. One notification per waiting spell
  after 5 min (`reminderAfter`), none for a spell that passed it before the app started. The band draws
  the other sessions in two columns, at work on the left and waiting on the right, at most 4 rows each (a full
  column gives its last row to `ещё N`, a link that opens the column to every session until `Свернуть`; the `opened`
  state, 0.7.0), and below them one row of rings against the prompt: the limits with
  their reset time (`5ч 03:10`, `нед пт 10:00`), then CPU and GPU with the value inside the ring
  alone, RAM and SSD with what is free beside it (`RAM 18,7 ГБ`); a ring’s details are a hidden row above it that the pointer on the ring reveals (`hover` scope),
  and warnings get rows of their own only while they hold. The band runs `ClaudeLimits --attention-json` itself only when the
  file is older than 10 s, in desktop sessions, at most every 10 s. `ClaudeLimits --attention` prints the menu.
- Data: only what Claude Code reports (`rate_limits.five_hour|seven_day` on the status
  line's stdin; `$.session.usage()` and `session.measure` in the mod). Never add network
  calls, credentials, cookies or the OAuth token.
- `~/.claude/limits.json`: `{"updated_at": <epoch s>, "five_hour": {"used_percentage": <0-100>,
  "resets_at": <epoch s>}, "seven_day": {...}}`, a missing window left out, written atomically.
  Write it only for a fresh reading: the status line when its session's numbers change, the mod
  on `session.measure`. An idle session must not overwrite a newer reading.
- Shared rules: green below 60 %, yellow (`systemOrange` in the menu bar) below 85 %, red from 85 %;
  data older than 30 min is grey in the menu bar; the forecast shows only after 10 minutes of a
  window and only when the current pace runs out before the reset.
- Language: `CLAUDE_LIMITS_LANG`, else the first macOS system language (`defaults read -g
  AppleLanguages`); `ru…` is Russian, anything else English. Every user-facing string exists in
  both: the status line script, `Strings` in `LimitsCore.swift`, `SystemStrings` in `SystemCore.swift`, `AttentionStrings` in
  `AttentionCore.swift`, `TEXT` in the mod's `limits.ts`, `SYSTEM_TEXT` in its `system.ts` and `ATTENTION_TEXT`
  in its `attention.ts`.
  `--lang` keeps the choice in `settings.json` `env` and in the launch agent.
- Plugin names starting with `claude-` are reserved, hence `limit-rings`.
- Menu bar item names and positions: the three items have names of their own (`claude-limits.limits`, `.system`,
  `.attention`) because the default `Item-N` names are shared by every app and macOS keeps a position by name, so
  a relaunch reshuffled the rings and one could land under the notch. `seedStatusItemPosition` (`AppDelegate.swift`)
  writes `NSStatusItem Preferred Position <name>` when it is missing (a higher number is further left; the system's
  own items use 93 to ~400) and never overwrites a ⌘-dragged one. AppKit drops the position of a hidden item, so the
  bell seeds it again each time it is shown. To see where the items are, ask System Events for the `status menu`
  elements of every process (`position`, `size`) and compare with `NSScreen.auxiliaryTopRightArea.minX`: an item
  that starts left of it is under the notch.
- Check icon changes without a screenshot:
  `bash menubar/build.sh && build/ClaudeLimits.app/Contents/MacOS/ClaudeLimits --preview build/preview.png`.

All tests must pass before a commit (CI runs the same on macOS):

```bash
bash statusline/test/run.sh && bash menubar/test.sh && claude plugin test mod/limit-rings && bash tests/install.test.sh
