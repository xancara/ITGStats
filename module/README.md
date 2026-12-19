# ITGStats.lua — Simply Love module

Streams live session stats from ITGmania to the ITG Stats Twitch extension backend.
One self-contained file; nothing secret lives in it.

**Requires:** ITGmania ≥ 1.2.0, Simply Love ≥ 5.8.1 ([why](https://github.com/xancara/ITGStats/wiki/Overview#requirements)).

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

### Digital Dance theme

Playing on [Digital Dance](https://codeberg.org/JNero/Digital-Dance-ITGMania) instead of
Simply Love? Use **`ITGStats-DD.lua`** instead of `ITGStats.lua`, and copy it into
`Themes/Digital Dance/Modules/` (create the folder if needed). Everything else above is the
same: the same `Save/itgstats.ini`, the same `HttpAllowHosts` line, the same `Debug=true`
indicator (on Digital Dance's song and course wheels). Checked against Digital Dance 1.1.5.

Use one file per theme, never both in the same `Modules` folder: the Simply Love file
mislabels judgments under Digital Dance (and the other way round), and two copies would
send everything twice. If you switch between both themes, each theme gets its own file.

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
Love doesn't track offsets there). **Very long songs** (marathons / full-length charts — the
longest run several hours) send a **sample** of the scatter's hit dots — one point per note
adds up to hundreds of thousands, too many to send in full — so the judgment scatter is a
little less dense than the in-game graph. Everything else stays exact: the histogram and the
timing figures (mean, median, standard deviation, worst hit) are computed from a full count
of every hit, and the density graph averages each group of measures rather than skipping
them, so a repeating burst pattern still reads as one. Every miss is always kept, so the red
miss markers still match the miss count. (A marathon with thousands of misses is the one
exception: past a few thousand, the markers are thinned evenly across the song so they still
fit, and the hit dots are dropped instead.) **In non-event mode** a long song eats more than
one stage — a marathon counts as three — so the game can reach "game over" right after it
and the module correctly ends the session there, starting a fresh one at the next wheel;
that is the game's stage budget, not a dropped connection. Non-ASCII titles/names are truncated bytewise at
protocol limits — a rare multi-byte character may be clipped at the boundary.
