# ITGStats.lua — changelog & feature list

The in-game **ITGmania / Simply Love module** that streams your live session to the ITG Stats
Twitch extension. This single file is the public home for both **what the module can do (and
since which version)** and the **rolling change history**. Feedback and bug reports are
welcome — see [module/README.md](README.md) for install/troubleshooting.

The version here matches `MODULE_VERSION` at the top of
[`ITGStats.lua`](ITGStats.lua); it is the module's own version, independent of the
Twitch extension's version. The change history follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

Requires ITGmania ≥ 1.2.0 and Simply Love ≥ 5.8.1.

---

## Feature list

| Feature | Since |
|---|---|
| Streams your live session to the ITG Stats extension over a secure WebSocket | 0.1.0 |
| Per-song results: score, grade, EX score, judgments, holds/rolls/mines, notes hit/total | 0.1.0 |
| Full evaluation detail per play: timing offsets (histogram/scatter), per-column judgments, life graph, NPS density + peak, stream breakdown, modifiers | 0.1.0 |
| Optional live in-progress updates (score, judgments, notes) while you play, throttled to ~2 s — toggled by `SendProgress` in the ini | 0.1.0 |
| Restart detection (in-gameplay Ctrl+R) and abort detection (escaping gameplay before results) | 0.1.0 |
| Session lifecycle: start, periodic summary, end — with reconnect/grace handling (5 minutes) | 0.1.0 |
| Optional profile-name sharing (`ShareProfileNames`), re-announced when a profile switches on a pad | 0.1.0 |
| Optional connection-status indicator on the song wheel (green connected / yellow connecting / red off) — opt-in via the hidden `Debug` ini flag as of 0.1.1 | 0.1.0 |
| Resilient networking: native auto-reconnect with backoff, bounded outbound queue, and dormancy on a bad/revoked key or a persistent rejection loop | 0.1.0 |
| Works in ITG, FA+, and Casual modes (Casual omits EX score and detailed evaluation data) | 0.1.0 |
| Live in-progress score reports your **EX score** when *Display EX Score* is on, matching your on-screen number | 0.1.1 |
| Autoplay detection: a song watched under autoplay is flagged so the overlay can dim it and leave it out of your session average — read per side and per attempt | 0.2.0 |
| Course & marathon support: every song in a course streams as its own play with per-song score, EX, grade, and judgments, plus the running course total at each song's start and end, and one whole-course evaluation detail (timing offsets + per-column judgments) at the end (ITG and FA+ modes) | 0.2.0 |
| Tournament mode: `TournamentKey=` joins the machine into an event-wide score feed; optional `MachineId=` label (defaults to the machine profile's ID) | 0.2.0 |
| Exact timing statistics and offset histogram on a song of any length -- a marathon's mean/median/standard deviation/worst hit are counted over every note, and only the scatter's dots are sampled | 0.2.0 |
| Digital Dance theme support: a separate `ITGStats-DD.lua` for `Themes/Digital Dance/Modules/` with correct judgments, the EX display setting, and the wheel indicator on Digital Dance's screens | 0.2.0 |

---

## [Unreleased]

### Added
- **Digital Dance theme support.** Streamers on the Digital Dance theme now get their own
  file, `ITGStats-DD.lua`, which goes in `Themes/Digital Dance/Modules/` instead of
  `ITGStats.lua`. It does everything the Simply Love module does, adjusted for how Digital
  Dance works: judgments are reported on the right windows (the Simply Love file would
  shift them all by one under Digital Dance, showing every Fantastic as a blue Fantastic),
  Digital Dance's *EX Score* display setting is honored live, and the `Debug=true` status
  indicator and the session start happen on Digital Dance's song and course wheels.
  Checked against Digital Dance 1.1.5. Use one file per theme, never both together.

### Fixed
- **A song in progress survives a stats-server restart.** If the server restarted (or lost
  your connection's data) while you were mid-song, the overlay showed nothing for that song
  until it ended -- on an hour-long marathon, an hour of blank overlay. When the module
  reconnects it now re-announces the song you're playing (and its restart count), so live
  updates pick up again right away.

### Added
- Autoplay detection. When a chart is watched under **autoplay** instead of played, the
  module now flags that play so the overlay can dim it and leave it out of your session
  average. It's read for each side and for each attempt: if you watch a song with autoplay
  on, then restart and play it for real, the finished play counts as a normal human play.
- **Course & marathon support.** Playing a course no longer goes untracked: every song in
  the course streams to the overlay as its own play, with a per-song score, EX score,
  grade, and judgment counts derived at each song transition, plus the **running course
  total** carried at each song's start and end so viewers can follow the whole course.
  Backing out mid-course closes out only the song you were on. Works in ITG and FA+ modes
  (Casual mode has no course play). At the end of a course the module also sends one
  **whole-course** evaluation detail (the timing offsets and per-column judgments that span
  the whole course) so the overlay's course header opens a course-wide breakdown; the
  individual songs inside a course still have no per-song detail view, because the game
  keeps that data only for the course as a whole (so the density graph and stream breakdown
  are omitted there). The running course total is the average across the songs you've played
  so far (not the whole course), and it works on **random / "re-rolled" courses** too —
  including the running EX total, which is built up from each song's own results rather than
  the course-wide totals the game can't provide for a re-rolled course. The `Debug=true`
  connection indicator also appears on the course wheel, and picking courses right after boot
  connects the same way the regular song wheel does.
- **Tournament mode.** Add `TournamentKey=` to `itgstats.ini` (get a key from the event
  organizer, or request one on the stats server's tournament page) and your machine's
  plays join the event's combined score feed and leaderboard — on top of your own
  channel's overlay, which is unchanged. Set `ShareProfileNames=1` too: tournament scores
  are grouped by player profile name. An optional `MachineId=` line gives your cab a
  label (like `LEFT-CAB`); leave it out and the machine profile's ID is used. A wrong,
  not-yet-approved, or expired tournament key never breaks your normal streaming — the
  module just carries on channel-only, and the extension's Configure page shows why.

### Changed
- The live score now tells the extension **which scoring system it's in** (EX vs ITG). When
  you play with Simply Love's *Display EX Score* on, the overlay labels your live score "EX"
  so it matches your game screen. A finished song always shows both your ITG and EX
  percentages. Decided per player; if you use the standard ITG score nothing changes.

### Fixed
- **Timing numbers on very long songs are now exact.** The mean, median, standard deviation
  and worst-hit figures under a song's detail view used to be worked out from the same
  thinned-down sample as the scatter dots, so on a marathon the "max error" was always
  understated and the averages could drift. The module now sends an exact count of every
  single hit alongside the dots, so those numbers -- and the histogram shape -- are right
  no matter how long the song is. Only the scatter dots are still sampled.
- The **note-density graph** on a very long song no longer flattens out. It used to keep
  every Nth measure, which on a song with a repeating burst pattern could land on the
  quiet measures every time (or the busy ones), drawing a flat line where the chart
  actually alternates. It now averages each group of measures, so the shape is the real
  one. The peak NPS figure is unchanged.
- The sampled scatter dots on a very long song no longer **line up with the chart's own
  rhythm**. Picking every Nth note could repeatedly land on the same beat of a repeating
  pattern and make your timing look biased early or late when it wasn't; the module now
  varies which note in each group it keeps.
- In a course, failing one song no longer marks every later song in the run as failed for
  that player. The game keeps a single fail flag for the whole course (a course counts as
  one "stage"), so once you failed a song it stayed set for the rest of the course -- and the
  module was copying that onto each following song's result. Each song's failed/passed status
  is now measured for that song alone. (This only showed up when a course kept going after a
  fail -- a two-player run where one player survives, or a fail-and-continue setting.)
- On very long songs the red **miss markers** in the detail view are no longer thinned out by
  the sampling used to keep the data small. Every miss is now shown, so the miss markers match
  the miss count next to them; only the (far denser, uncountable) hit dots are sampled. On a
  marathon with *thousands* of misses -- more than the detail view can carry on its own -- the
  markers are now thinned evenly across the whole song instead of being cut down to a handful,
  or, on some charts, vanishing altogether: a 250,000-note marathon played with a 5% miss rate
  previously showed no red markers at all.
- Very long songs now keep their end-of-song detail (the timing-offset histogram/scatter,
  the density graph, and per-column judgments). Before, a long chart produced so many data
  points -- the game records one timing per note and one density value per measure, tens of
  thousands on a multi-hour song (the longest songs run 7+ hours / ~200,000 notes) -- that
  the detail was too big for the stats server to accept, so it was dropped and that song's
  graphs came up blank. The module now sends a representative sample of those points for
  extreme-length charts, keeping the detail within the size limit no matter how long the
  song is; the graphs look the same. The module also no longer attempts to send any
  over-limit message the server would reject anyway.
- Backing out of a song or a course entry now reliably ends that play. Before, some
  back-outs (seen with courses) left the play stuck as "in progress," and starting the same
  course again folded the new attempt into the old one so two separate runs looked like one
  course. The module now also treats "landed back on the song/course wheel with a play still
  going" as a back-out, so the play is closed no matter which way the game routes out of
  gameplay.
- The sample `itgstats.ini` (and the ini examples in the docs) no longer show `#` comments
  on the same line as a setting. The game's ini parser keeps everything after `=` as the
  value, so copying the old sample corrupted settings — `ShareProfileNames` silently read
  as off, and the placeholder `TournamentKey=itgt_` line sent a garbage tournament key
  (which a pre-0.2.0 stats server rejects outright, sending the module dormant). Comments
  now sit on their own lines, and the optional keys ship commented out. If you copied an
  older example, remove any text after a value and delete placeholder lines.

## [0.1.2] — 2026-06-23

### Changed
- Renamed the module file to **`ITGStats.lua`** (was `TwitchStats.lua`). If you're updating,
  download the new file and delete the old one from `Themes/Simply Love/Modules/` so you don't
  run both.
- The config file is now named **`itgstats.ini`** (section `[ITGStats]`). New keys you copy
  from the config page come pre-named this way. **No action needed if you already set things
  up** — the module still reads a legacy `Save/TwitchStats.ini` (and its `[TwitchStats]`
  section), so existing installs keep working untouched. The new name is read first when both
  exist; rename your file whenever it's convenient.
- The on-screen status indicator and messages now read **`ITGStats:`** instead of
  `TwitchStats:`.

## [0.1.1] — 2026-06-16

### Changed
- Live in-progress score updates now send your **EX score** when you have Simply Love's
  *Display EX Score* turned on, so the live number on stream matches the score on your
  screen. It's decided per player, and anyone using the standard ITG score is unaffected.
- The song-wheel connection indicator is now **off by default**. Add `Debug=true` to
  `Save/TwitchStats.ini` to show it while troubleshooting your connection; leave it out for
  a clean screen during normal play. (The config page never writes this line — add it by
  hand.)

## [0.1.0] — 2026-06-15

Initial public release.

### Added
- Streams your live ITGmania session to the ITG Stats Twitch extension: songs played,
  scores, grades, EX scores, judgment counts, restarts, holds/rolls/mines, and notes.
- Full per-song evaluation detail for the overlay's detail view: timing-offset histogram and
  scatter, density (NPS) graph with life line and fail point, per-column (per-arrow)
  judgments, stream breakdown, and active modifiers.
- Optional live in-progress updates while you play (enable `SendProgress=1` in
  `Save/TwitchStats.ini`).
- Restart and abort detection so the overlay reflects retries and bailed attempts correctly.
- Optional profile-name sharing (`ShareProfileNames=1`) with per-profile attribution.
- On-song-wheel connection indicator and resilient, self-throttling networking that goes
  quiet on a bad key rather than hammering the server.
