# B-Impression (English)

A local-first archive for your Bilibili watch history and favorites, with one
feature the official product does not have: **invalid tracking**. Favorites die.
In a real archive of about 14,000 favorites, roughly 15% were already gone. Every
scan re-checks each favorite, so "what disappeared, when, and what it used to be"
becomes a list you can search instead of a memory you lose.

The full Chinese documentation is in [README.md](README.md). This page is the
short English guide.

## What you need

- Windows 10 1809+ or Windows 11
- Windows PowerShell 5.1 (built into Windows; nothing to install)
- Edge or Chrome (only used to render share cards and screenshots)

## What you get

| Output | Example |
|---|---|
| `收藏总表.jsonl` (favorites master) | ~14k rows with `invalid` / `invalid_since` |
| Invalid list | ~2,000 dead favorites with time, uploader, folder, cover |
| `*.md` per folder | readable tables grouped by favorite folder |
| Cover snapshots | ~12k 320px covers, so a dead video is still recognizable |
| Watch history `YYYY-MM.jsonl` | last ~1200 items, incremental daily |
| Reports `report-*.md` | watch time, categories, uploader ranking, completion |
| Encrypted backup `.7z` | AES-256, two targets, keeps the latest 5 |

## Quick start

1. **Sign in once** from the tray menu. The session file under the login-state
   folder is equivalent to your account: do not copy it, do not upload it.
2. **First run**: tray → *Collect watch history now*. A full favorites scan takes
   about 20 minutes; the daily increment takes seconds.
3. **Read the settings page**: tray → *Features & settings*. Change a switch and
   it saves immediately; scheduled-task changes apply only after *Apply scheduled
   tasks*.
4. **Set the schedule** under *Schedule & automation*.
5. **Back up** under *Share & backup*: fill the targets and build one archive
   manually before relying on the schedule.

## Distribution build and AI entry points (0.1.2)

The same code base ships in two modes: **local mode** (your own `config.json` explicitly enables the login state) and **distribution mode** (`AllowLogin=false`, `DistributionMode=true` by default — anonymous reads work; set `AllowLogin=true` and restart the tray to get the local feature set).

- Installer: `dist-update\B印象-Setup-0.1.2-local.exe` (Inno Setup, unsigned) or the portable zip (`B印象.exe` / `scripts\setup.ps1`).
- `scripts\ai\ai-index.ps1` — L0 manifest for AI consumers (`bili-ai-index/0.1`): sources, sizes, freshness, presets, tools.
- `scripts\ai\actions.ps1` — AI-triggered actions: `find` (local watch-history titles first; `-Online` appends Bilibili public-search candidates), `open`, `play` (`-Player dandanplay|mpv|system`), `download` (writes `meta.json` only; no bundled downloader), `log`. Every call appends one line with `origin:"ai"` to `<DataRoot>\_ai\actions.jsonl`; `-NoLog` is a read-only test.
- `scripts\ai\ai-setup.ps1` — probe dandanplay / mpv / PotPlayer and write `<DataRoot>\_ai\players.json`. `scripts\ai\actions.ps1 -Action play -Player dandanplay` maps a local file to the dandanplay library and loads it through its remote API (`127.0.0.1:808`).
- `scripts\ai\preset.ps1` (6 read-only presets), `scripts\ai\signals.ps1` (behaviour signals L0–L4), `scripts\ai\revisit.ps1` (delayed revisit queue), `scripts\ai\eval.ps1` (offline rule-based scoring).
- The release zip ships without `config.json`. Run `scripts\setup.ps1 -Yes -DataRoot <path>` first, or pass a data root explicitly: `scripts\ai\ai-index.ps1 -DataRoot <path>` / `-ConfigFile <path>`; `scripts\ai\actions.ps1` and `scripts\ai\ai-setup.ps1` accept `-DataRootOverride <path>`.
- Full Chinese guide: `docs\AI引导-观看动作-20261226.md`. Testing guide: `docs\独立测试引导-20261226.md`.

## English UI

Set `"UiLanguage": "en-US"` in `config.json`, or use *Advanced → UI language*.

- Tray menu, notices, the settings page, share cards, and the paste-ready post
  text switch to English.
- Data paths, folder names, video titles, and uploader names stay as-is — they
  are your data, not interface copy.
- The translation lives in an inline dictionary in `settings.html` plus
  `assets/lang/en-US.json`; any missing string falls back to Chinese, so the page never
  shows a blank or throws.

## Risks (read once)

| | Risk | What you should know |
|---|---|---|
| red | **Account** | Uses the web client endpoints, not an open API. Higher frequency means rate limits, temporary blocks, or a lost session. Endpoints can change at any time. |
| red | **Privacy** | A watch history can reveal political leanings, emotions, and health. Data is written locally and never uploaded. |
| orange | **Sharing** | Cards and archives are generated locally; *you* decide whether to publish them. Covers and titles are not yours to redistribute. |

## Limits

- Invalid tracking covers **favorited videos only**. Feed posts and articles have
  no reliable invalid signal, so they are not tracked.
- Anonymous (not signed in) access can read public video metadata, but watch
  history, favorites, and follows require a signed-in session.
- Windows-only by design. No cloud, no account system of its own, no telemetry.

## Repository map

The root holds docs, example config, version metadata and the two Windows launchers (`B印象.exe` for tray / settings / first-run wizard, `B印象-卸载.exe` for uninstall). Every top-level directory has its own short `README.md`.

| Directory | What it is for |
|---|---|
| [`scripts/`](scripts/README.md) | Runnable PowerShell entry points: top-level `collect` / `run-task` / `tray` / `settings-server` / `setup` / `uninstall` / `query` / `open-bimpression`, plus `ai/` (read-only AI presets and actions), `ops/` (backup, restore, checks), `ui/` (settings page, share card, GUI smoke) and `ext/` (extension-side collection). |
| [`lib/`](lib/README.md) | Shared PowerShell helpers only: path map, atomic writes, locks, scheduler kernel, card painting, revisit diff, UI language packs. |
| [`assets/`](assets/README.md) | Shipped static resources: icon and cover, notification chime, `lang/` (zh-CN, en-US) and `share/` (card, post and backup-readme templates). |
| [`build/`](build/README.md) | Launcher sources in `src/` (C#), `build-exe.ps1`, `build-release.ps1`, `build-installer.ps1`, `inno/` and the PSScriptAnalyzer settings. |
| [`docs/`](docs/README.md) | Product and developer documentation; start at [`docs/README.md`](docs/README.md). |
| [`tests/`](tests/README.md) | Windows PowerShell 5.1 Pester 3.4 tests and fixtures (`tests\run.ps1`, 231 tests). |
| [`tools/`](tools/README.md) | Maintenance helpers: `regress.ps1`, encoding / secret scans, redacted diagnostics, first-run e2e, screenshot experiments. |
| [`mcp/`](mcp/README.md) | Read-only MCP stdio server for AI clients (`server.ps1`, three tools) and its smoke test; not shipped in the release archive. |

Day-to-day files: `config.json` (your settings, never shipped), `B印象.exe` and `B印象-卸载.exe` (built into the root by `build\build-exe.ps1`, the only copies), `scripts\ui\settings.html` and `settings.schema.json` (settings UI), `scripts\settings-server.ps1` (loopback HTTP server behind the tray), `scripts\tray.ps1` (tray icon, menus, floating card, notifications), `scripts\collect.ps1` (history / favorites / feed collector), `scripts\query.ps1` and `scripts\ops\report.ps1` (read-only query and report), `scripts\ui\share.ps1` (share card and paste-ready post text), `scripts\ops\backup-package.ps1` (portable archive backup), `scripts\ops\doctor.ps1` and `scripts\ops\selftest.ps1` (health checks), `scripts\ops\verify-files.ps1` (SHA256 check of a release), `tools\regress.ps1` (encoding + static analysis + self test + Pester).
