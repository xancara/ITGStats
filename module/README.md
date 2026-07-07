# ITGStats.lua — Simply Love module

Streams live session stats from ITGmania to the ITG Stats Twitch extension backend.
One self-contained file; nothing secret lives in it.

**Requires:** ITGmania ≥ 1.2.0, Simply Love ≥ 5.8.1 ([why](../docs/RESEARCH.md#1-chosen-minimum-versions-decision)).

## Install (streamer)

1. Copy `ITGStats.lua` into `Themes/Simply Love/Modules/` (create the folder if needed).
2. On Twitch, open the extension's **config page** and generate your key — it shows a
   pre-filled `itgstats.ini` to copy. Save it as `Save/itgstats.ini`.
3. Add the stats server host to `HttpAllowHosts` in `Save/Preferences.ini` (comma-separated;
   keep the existing entries), and make sure `HttpEnabled=1`. Edit while the game is closed —
   these preferences are read once at startup.
4. Start ITGmania and play — by default the module runs silently with no on-screen UI.
   To verify or troubleshoot the connection, add `Debug=true` to the ini (see below): the
   song select screen (and the course wheel in course mode) then shows a small status
   indicator in the top-left corner — green **ITGStats: connected**, yellow
   **connecting...** (retrying with backoff), red **off** (dormant — check the
   messages/log for why).

`Save/itgstats.ini` reference. **`#` comments must sit on their own line** — the game's
ini parser keeps everything after `=` as the value, so a comment placed after a setting
corrupts it (`ShareProfileNames=1  # note` silently reads as *off*):

```ini
[ITGStats]
# from the config page; shown exactly once
ApiKey=itgs_…
Url=wss://ebs.example.com/ingest
# 1 = live mid-song updates (throttled to 1 per 2 s)
SendProgress=1
# 1 = send profile display names to viewers (required =1 for tournament mode)
ShareProfileNames=0
# optional: joins a multi-machine event feed — paste a real key and remove the
# leading '#'; never leave a placeholder value on this line
#TournamentKey=itgt_…
# optional label for this machine inside a tournament
#MachineId=LEFT-CAB
# optional, hand-add: show the song-wheel connection indicator. Absent/false =
# hidden (normal play). The config page never writes this line.
#Debug=true
```

The config page generates everything except `MachineId` and `Debug` (and it only writes
`TournamentKey` when you paste one into its Tournament mode card — which also switches
`ShareProfileNames=1`, since tournament scores are grouped by player profile name).
`Debug` is a hidden flag you add by hand when you want the connection indicator on the
song wheel; leave it out for a clean screen during normal streaming. `MachineId` labels
this machine on the broadcaster's config page during a tournament (never shown to
viewers); left out, the machine profile's ID is used. A wrong, not-yet-approved, or
expired tournament key never interrupts normal streaming — the module carries on
channel-only and the config page's Status card says why.

Older installs used `Save/TwitchStats.ini` with a `[TwitchStats]` section. That still works —
the module reads the new name first and falls back to the old one — so you don't need to
rename an existing file.

## Troubleshooting

The song-wheel status indicator referenced below only appears when `Debug=true` is in the
ini — add it (see Install step 4) before relying on the indicator to diagnose anything.

| Message / symptom | Fix |
|---|---|
| `no Save/itgstats.ini found` | Copy it from the extension config page; save in `Save/`. |
| `missing ApiKey or Url` | Re-copy the ini from the config page; don't hand-edit the key. |
| `ITGmania blocked the connection… HttpAllowHosts` | Add the EBS host to `HttpAllowHosts` in `Save/Preferences.ini` (game closed), keep `HttpEnabled=1`. |
| `API key rejected` | Key was mistyped or never issued — re-copy from the config page. |
| `API key was revoked/rotated` | Someone clicked Regenerate — update the ini with the new key. |
| Overlay frozen mid-song | Harmless: the module reconnects with backoff and re-sends what it can (last ~50 events, newest 5 detail blobs). |
| Module silent after repeated failures | It goes dormant rather than spam-reconnecting; restart ITGmania after fixing the cause. |
| Indicator stuck on yellow `connecting...` | The connection never completes: server down, TLS problem, or the proxy is not passing WebSocket upgrades. Check `https://<host>/healthz` (with `DIAG_ALLOW_IPS` set, it lists every connection attempt and why it failed). |
| Indicator red `off` | The module went dormant — the SystemMessage at startup / `Logs/log.txt` says why (bad key, blocked host, etc.). Fix, then restart ITGmania. |

Notes: demonstration/attract play and Simply Love's routine mode (two players sharing one
chart) are intentionally not recorded. **Courses and marathons are recorded per song**
(ITG and FA+ modes; Casual has no course play) with per-song scores derived at each song
transition — but no per-song evaluation detail view, since the game only keeps that data
for the course as a whole. On **random courses** the running course EX total is omitted
(the game keeps no step totals for a course it re-rolls each play; its own eval screen
shows EX 0.00 there) — per-song EX and the running ITG total still work. Casual game mode sends scores but no per-play detail (Simply
Love doesn't track offsets there). Non-ASCII titles/names are truncated bytewise at
protocol limits — a rare multi-byte character may be clipped at the boundary.

## Developer testing

Logic harness (runs the real module under a Lua VM with SM5 stubbed):

```
npm test -w tools          # includes tools/test/lua-module.test.ts
```

Against a live mock EBS (asserts the canonical fixture stream):

```
npm run mock-game -w tools -- listen --port 8089
```

Then in `Save/itgstats.ini` set `Url=ws://127.0.0.1:8089/ingest` (plain `ws://` locally;
the mock accepts any path, but the real EBS requires `/ingest` — keep the habit), and add
`127.0.0.1` to `HttpAllowHosts` in `Save/Preferences.ini` (host only — ports/paths are
never part of the allowlist match).

To *see* the data in the actual overlay UI while you play, run the full local stack
instead of the mock: local EBS + vite + `dev.html` — walkthrough in
[extension/README.md](../extension/README.md#local-overlay-preview-no-twitch-needed).

## Manual test matrix (Phase 1 acceptance — run on real ITGmania, record results)

| Case | ITGmania | SL | Result | Notes |
|---|---|---|---|---|
| Module loads, zero Lua errors (clean SL install) | 1.2.x | 5.8.x | ☐ | |
| P1-only 3-song session matches fixture stream | | | ☐ | `mock-game listen` |
| P1+P2 versus, different difficulties | | | ☐ | |
| P2 joins mid-session (`players_changed`) | | | ☐ | |
| Restart ×2 mid-song (Ctrl+R, event mode) | | | ☐ | |
| Replay from evaluation (Ctrl+R on eval) | | | ☐ | |
| Fail mid-song (detail has `deathSecond`) | | | ☐ | |
| Rate mod (e.g. 1.2x) | | | ☐ | |
| Back out of song early, pick different song | | | ☐ | |
| Back out, re-pick same song (fresh play, not restart) | | | ☐ | |
| Close game mid-song (`session_end` best effort) | | | ☐ | |
| FA+ game mode judgment mapping | | | ☐ | verify W0 shift (module TODO) |
| Casual mode → scores only, no detail | | | ☐ | |
| Autoplay watch → row dimmed "AUTO", excluded from avg | 1.3.x | 5.9.x | ☐ | v0.2.0; watch→restart→real play ends unflagged |
| Course run → per-song rows + running total; totals match the eval screen | 1.3.x | 5.9.x | ☐ | v0.2.0; verify per-song delta math; **needs a v0.2.0 EBS** — a 0.1.x EBS silently drops course frames |
| Random course → per-song EX present, running course EX omitted; indicator shows on course wheel | 1.3.x | 5.9.x | ☐ | v0.2.0; SL's own eval shows EX 0.00 (engine keeps no trail radar) |
| Restart *within* a course entry | 1.3.x | 5.9.x | ☐ | v0.2.0; expected: abort + fresh course group (see docs/deferred-work.md) |
| Back out mid-course → only current song closes | 1.3.x | 5.9.x | ☐ | v0.2.0 |
| Casual-mode course → no course events (untracked) | 1.3.x | 5.9.x | ☐ | v0.2.0 |
| Tournament: two machines, one key → merged feed + leaders | 1.3.x | 5.9.x | ☐ | v0.2.0; needs an approved key |
| Tournament: pending/wrong key → channel-only, status says why | 1.3.x | 5.9.x | ☐ | v0.2.0 |
| Missing ini → friendly message, dormant | | | ☐ | |
| Wrong key → dormant after 3 rejects | | | ☐ | |
| Host not in HttpAllowHosts → actionable message | | | ☐ | |
| `wss://` to real EBS on Windows | | | ☐ | TLS/CA bundle path |
