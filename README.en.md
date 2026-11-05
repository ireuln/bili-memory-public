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

## English UI

Set `"UiLanguage": "en-US"` in `config.json`, or use *Advanced → UI language*.

- Tray menu, notices, the settings page, share cards, and the paste-ready post
  text switch to English.
- Data paths, folder names, video titles, and uploader names stay as-is — they
  are your data, not interface copy.
- The translation lives in an inline dictionary in `settings.html` plus
  `lang/en-US.json`; any missing string falls back to Chinese, so the page never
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

## Files

```
config.json            settings (UiLanguage lives here)
settings.html          local settings UI (inline EN dictionary)
settings.schema.json   single source of truth for settings
settings-server.ps1    loopback-only HTTP server behind the tray
tray.ps1               tray icon, menus, floating card, notifications
collect.ps1            history / favorites / feed collector
query.ps1 report.ps1   read-only query and report
share.ps1              share card + paste-ready post text
backup-package.ps1     encrypted archive
doctor.ps1 selftest.ps1  health checks
tools/regress.ps1      encoding + static analysis + self test (+ gui smoke)
```
