---
name: team-windows-system-update
description: "Use when updating winget/scoop/Hermes on a team Windows PC."
version: 1.1.0
author: Hermes
license: MIT
platforms: [windows]
metadata:
  hermes:
    tags: [windows, winget, scoop, hermes, update, fleet]
    related_skills: [hermes-windows-team-deploy, windows-batch-scripting, hermes-desktop-app-lifecycle, scoop-windows-maintenance]
---

# Team Windows full system update (winget + scoop + Hermes Agent)

## When to use
- A team Windows PC needs its whole toolchain brought up to date: winget packages,
  scoop apps/buckets, Hermes Agent + Hermes Desktop.
- Right after a fresh HermesTeamSetup install, and for recurring maintenance.

## Where the automation lives
The HermesTeamSetup project (git-managed team share):

    \\hmcwfs01\기술연구소$\58-3 기구팀 공유폴더\HermesTeamSetup

Run from the project folder:

    powershell -NoProfile -ExecutionPolicy Bypass -File Setup-Hermes.ps1 -Mode update

`-Mode systemupdate` is an explicit alias of the same routine; `Update-Hermes.bat` in
the project folder is the double-click launcher.

## What the routine does (order matters)
1. **winget** — `winget upgrade --all --silent` with agreement flags (skipped when
   winget is absent).
2. **scoop** — `scoop update` (Scoop itself + every bucket) then `scoop update --all`
   (every app), then a `scoop status` log tail.
3. **Hermes** — `hermes update` then `hermes desktop --build-only` (REQUIRED:
   `hermes update` does NOT rebuild the Desktop shell). In-session runs skip
   `hermes update` — see Self-kill guard.
4. **Team config convergence** — re-applies the provider block (STEP 8b), the image
   generation/editing block (STEP 8c), and deploys the bundled team skills (STEP 8d).
5. **Relaunch** — everything that was closed for the update is restarted at the end.

## Intelligent process handling
Before each update segment the script snapshots the running processes relevant to it,
closes them gracefully (`CloseMainWindow` -> wait 4 s -> force kill), and records them
in a relaunch queue:
- `scoop` — processes whose executable lives under `%USERPROFILE%\scoop\apps\<leaf>\current\`
- `desktop` — `Hermes.exe` under `%LOCALAPPDATA%\hermes\hermes-agent\apps\desktop`
- `gateway` — a process whose command line contains both the `hermes_cli.main`
  and `gateway` tokens (intervening args tolerated: the real command line is
  `python.exe -m hermes_cli.main --profile default gateway run --quiet`;
  launcher-form `hermes.exe gateway ...` is also detected). A strict
  `hermes_cli.main\s+gateway` regex misses the `--profile` form and misclassifies
  the gateway as an interactive session.
- `hermes` — other `hermes_cli.main` sessions (interactive CLI chats: closed, NOT relaunched)
- `winget` — best-effort heuristic: processes under `%LOCALAPPDATA%\Programs` or
  `Program Files*` whose executable name (>= 3 chars, word-boundary match) appears in the
  `winget upgrade` list. It can miss or over-match; leftover failures are reported for
  manual follow-up.

Gateway stop prefers `hermes gateway stop` and falls back to `taskkill /T /F` on the
detected PID; restart prefers `hermes gateway start` (scheduled task `Hermes_Gateway`)
and falls back to a hidden `hermes gateway run`. Interactive hermes sessions are never
relaunched. The relaunch queue dedupes by executable path (Electron multi-process apps
are relaunched once).

## Self-kill guard
If the updater itself runs inside a Hermes session (agent terminal, Desktop chat),
stopping the gateway or Desktop would kill the script mid-run. The script walks its own
ancestor chain (`Win32_Process.ParentProcessId`), never kills any ancestor, and when the
chain contains `Hermes.exe` / `hermes.exe` / `hermes_cli.main`:
- does NOT stop or restart the gateway,
- SKIPS the `hermes update` step: `hermes update` stops the Windows gateway before
  updating (to release file locks), and that shutdown cascades into killing the
  updater's own process tree (observed: exit -15, "previous update ... interrupted
  (last stage: snapshot)"). Desktop rebuild, team-config convergence, and the
  relaunch queue still run,
- reports that a full update must happen from an external shell.
For a fully automated update, run it from an external terminal or double-click
`Update-Hermes.bat` outside any Hermes session.

## Verification
- Summary table: FAIL 0. Log: `%LOCALAPPDATA%\HermesTeamSetup\logs\update-*.log`
  (UTF-8 — read the log, not stdout; the PS 5.1 console is cp949).
- `scoop status`, `hermes --version`, and the relaunched Desktop show the new versions.
- Provider/image round-trip checks run as part of the convergence step
  (`-SkipProviderCheck` skips the inference round-trip).

## Configuration toggles (hermes-setup.json > systemUpdate)
`winget`, `scoop`, `hermes` (segment switches), `restartRunning` (relaunch queue),
`wingetTimeoutSeconds` (default 3600).

## Pitfalls
- Scoop "still running" errors mean an app (or its autostart) holds files under
  `scoop\apps\<app>\`; the routine closes those first now. If one survives, close it
  manually and rerun.
- winget machine-wide installers may need elevation; a non-elevated run reports
  per-package failures — rerun those elevated.
- Never run the updater from inside the gateway it would restart (self-kill); the
  ancestor guard prevents it, but prefer an external shell for full automation.
- `hermes update` stops the Windows gateway before updating ("Stopping Windows gateway
  process(es)"); the gateway exit cascades to every descendant process. An updater run
  inside a Hermes session is a descendant of the gateway, so it dies mid-update
  (observed: exit -15). In-session runs therefore skip `hermes update`; use
  `Update-Hermes.bat` from an external terminal for the full cycle. External runs pass
  `--yes` so prompts cannot block an unattended update.
- Gateway detection must tolerate intervening arguments: the live gateway command line
  is `python -m hermes_cli.main --profile default gateway run --quiet`. A strict
  `hermes_cli.main\s+gateway` regex misses it, misclassifies the gateway as an
  interactive session, and kills it without restart (observed: SIGKILL, "exited
  UNCLEANLY"). Match the `hermes_cli.main` and `gateway` tokens separately (word
  boundaries).
- `hermes update` does not rebuild the Desktop; every update path ends with
  `hermes desktop --build-only`.
- Git operations directly on the UNC share need a `safe.directory` exception for the
  share path on each machine (git treats network repos as dubious ownership):
  `git config --global --add safe.directory "%(prefix)///hmcwfs01/기술연구소$/58-3 기구팀 공유폴더/HermesTeamSetup"`