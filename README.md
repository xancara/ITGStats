# ITGStats

Streamers -- Jump to [module/README.md](module/README.md) for instructions, or the
[wiki](https://github.com/xancara/ITGStats/wiki) for the full step-by-step setup with screenshots.
Running an event? See the [Tournament organizer guide](https://github.com/xancara/ITGStats/wiki/Tournament-Organizer-Guide).

Playing on the **Digital Dance** theme? Use [module/ITGStats-DD.lua](module/ITGStats-DD.lua) in
`Themes/Digital Dance/Modules/` instead of `ITGStats.lua` - see the
[Digital Dance install notes](https://github.com/xancara/ITGStats/wiki/Module-Installation#digital-dance-theme).

[For Viewers](#For-Viewers)

---
### A twitch extension and module for ITGmania 1.2.1+ and SimplyLove 5.8.1+ (or Digital Dance 1.1.5+)

<img width="952" height="668" alt="ITGStats-Screenshots" src="https://github.com/user-attachments/assets/c6541521-02ec-403a-b9b9-9b8c0fed710a" />

---

***ITGStats*** adds a small, unobtrusive **"ITG Stats" pill** in the corner of the stream.
Clicking it opens a panel with everything that happened in the current session - viewers
can browse it at their own pace without interrupting the broadcast. When you aren't in an
active session the overlay hides itself completely, so it never clutters your layout.

**Session view** - for each active player (P1, P2, or both):

- The list of songs played this session: title, artist, difficulty, meter, and rate mod.
- The score on each song (ITG percent and **EX score** when EX scoring is on), letter
  grade, restart count, and notes hit / total.
- Live "▶ playing" status on the song in progress, updating as you play.
- Session totals: songs played, average score, steps hit (Completed / Total -- Total also
  counts steps from restarted attempts), and session duration. The average skips 0.00
  bail-outs and autoplay.
- Supports Singles and Doubles for stats layouts and knows when the player switches between them.
- **Courses and marathons** show as a group: the course name, progress ("2/4") and the
  running course score, with each song underneath.
- Songs watched on **autoplay** are dimmed and tagged "AUTO".
- A 100% score gets a shining outline (blue for a quad, purple for a 100% EX quint).

**Per-song detail** - viewers click any completed song to see the full Simply-Love-style
evaluation, reproduced faithfully:

- **Judgment totals** with the FA+ split - blue Fantastic (Fa+) and white Fantastic (Fan)
  shown separately, then Excellent / Great / Decent / Way Off / Miss, in Simply Love's
  colors.
- **Timing stats** exactly as SL's evaluation header reports them: mean absolute error,
  mean (signed) error, standard deviation ×3, and max error.
- **Offset histogram** - the per-tap timing distribution, binned to 1 ms like SL.
- **Density · scatter · life** graph - chart NPS per measure with the judgment scatter and
  your life-meter line overlaid (including the fail point if you died).
- **Per-arrow judgment breakdown** - W0–W5 / Miss per column, early-hit markers, and
  misses-because-held, mirroring SL's per-column pane (4 panels for singles, 8 for doubles).
- The **stream breakdown** and the **modifiers** you used.

**Multiple profiles** - if you enable profile names (see options), each profile that
submits scores gets its own tab, so a guest's scores don't get mixed with yours. With four
or more profiles the tabs become a dropdown.

**Tournament tab** - when the streamer's machine is part of a multi-machine event, viewers
get a "Tournament" tab: a head-to-head leaderboard, the current matches on every cabinet
with live scores, and the latest plays from every machine. Each event also has a public
results page.

**Panel and mobile** - besides the video overlay, the extension can sit in a **panel**
under the stream (always open, no click needed), and it works in the **Twitch mobile
apps** with a touch-friendly layout.

The overlay automatically follows the viewer's Twitch **light/dark theme**.

## For Viewers

The ITGStats extension has been officially released and no longer requires the "accept" click!

You will see the "ITG Stats" pill shaped marker pop up (seen just below the "Live" icon on the stream) as soon as the player connects to the server from their game. 
You can interact with the extension from there.

<img width="1202" height="785" alt="image" src="https://github.com/user-attachments/assets/fe3bb652-5683-4b68-9971-3f4abdb040b5" />

With the v0.2.0 extension update, ITG Stats also works as a **panel** under the stream and in
the **Twitch mobile apps**. Until that update is live on Twitch, it is a desktop video
overlay only. See the road map below.

## Current Roadmap
---
## ITGStats v0.2.0 (in testing)

The module for this version is on this branch: [module/ITGStats.lua](module/ITGStats.lua).
What changed, in detail: [module/CHANGELOG.md](module/CHANGELOG.md).

**Bug Fixes**
* ~~**Live Updates:** Fixed an issue where the ITG score displayed during live updates while "Display EX score" was enabled. This is already fixed in the module just not on the display side.~~
* **Scatterplot Inversion**: Late hits now plot above the center line and early hits below, matching Simply Love ([#1](https://github.com/xancara/ITGStats/issues/1)).
* **Very long songs:** marathons no longer end the session partway through, and their timing stats and histogram are exact.

**Enhancements**
* **Average Score:** Excluded 0.00 scores from the calculated average score.
* **Step Counts:** Notes hit during restarts are now properly added to the session's total step count.
* **Autoplay Detection:** Added an autoplay label/indicator (dimmed UI) to the session list.
* **Quad / quint shine** on 100% scores.
* **Overlay position:** streamers pick the corner the pill sits in from the Configure page.

**New Features**
* **Tournament Mode:** Aggregate multiple machines (via `MachineId`) and channels into a single, unified stat stream: a Tournament tab with a head-to-head leaderboard and live current matches, plus public results pages kept for 60 days after the event. Organizers request an event key, which is approved by hand (each machine still needs its own channel key). See the [Tournament organizer guide](https://github.com/xancara/ITGStats/wiki/Tournament-Organizer-Guide).
* **Course & Marathon Support:** Comprehensive tracking for grouped song bundles.
    * Calculates and displays individual "Live Derived" scores for each song within a course using live judgment data.
    * Tracks and displays the cumulative "Course Score" at the start and end transition points of each song.
    * Visually groups related songs together under the parent course data.

**Extensions**
* **Panel Extension:** The panel module now renders immediately rather than requiring the Pill.
* **Mobile Extension:** Added mobile support, implementing minor UI tweaks to ensure mobile friendliness.

---

## ITGStats v0.3.0 (planned)

**New Features**
* **Scoring-only cabinet keys:** a tournament cabinet with no Twitch stream can send its scores into the event without needing its own Twitch account.
