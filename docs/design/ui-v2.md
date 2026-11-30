# macOS UI v2: behavior and implementation plan

Status: design agreed screen by screen on 2026-11-28 and **implemented** on the
macOS app (see the tickets in `.scratch/ui-v2/issues/`). The reference is the
FigCraft page **Ascolto / v2 (macOS)** in `ascolto.figcraft`. It supersedes the
UI shown on the other two pages and the surfaces described in
[redesign.md](redesign.md), which remains the record of the pre-v2 UI.
Linux keeps its current UI.

This note holds the rules the screens do not show.

## General rules

- Two destinations: **Call** and **Settings**. There is no Home. The window opens
  on Call.
- The sidebar is the same everywhere. Settings pages are indented under Settings
  while one is open. There is no "back" link in Settings.
- Breadcrumbs appear only on real second-level pages (under Advanced).
- Italian copy says **"riassunto"**, never "recap". File names (`recap.md`) do
  not change.
- Settings configure; actions on a call live in that call's detail.
- An unavailable action is removed, not greyed out with a warning under it. Say
  why quietly in the nearby status line.
- Destructive or data-leaving actions need confirmation.
- Icon-only buttons have a tooltip and an accessibility label.

## Shortcuts and upgrade

- ⌘L toggles live translation and ⌥⌘L shows the live panel, both from the
  Ascolto status menu while it is open. They are menu shortcuts, not global
  hotkeys; the live panel footer shows ⌥⌘L because that is where the panel is
  raised from.
- A macOS profile that stored the old "monitoring suspended" preference keeps
  no control for it: automatic start is not suppressed by that value. Live
  speaker relabelling and pause/resume events remain deferred.

## Call list (screens 01)

- Large filled search pill; rows are one card per call, grouped by day, title
  first, no leading icon. Only "audio only" is coloured.
- Setup banner and a Settings badge appear while a required permission is
  missing. The badge counts required permissions only.
- The call being recorded is the first card, with pause and stop. Pause keeps
  the same session open and replaces the paused interval with silence, so the
  card, menu and live panel read the same paused state and resume continues the
  call. Stop asks for a second click ("Termina?") and also works while paused.
  Keep this card visible while searching. Clicking the card outside its
  buttons opens the call's detail on its live **Transcript** tab: the same
  turns as the live panel (speaker, time, original and the translation under
  it when there is one), refreshed as people speak, with no audio bar, player
  or cloud action. Before the first turn it says "The live transcript appears
  here as people speak.". While the call records, the detail header keeps
  Pause/Continue and Stop in place of Delete, with the same "Termina?"
  confirmation as the card and disabled while the call saves. When the call
  ends, an open detail reloads with the final transcript and Delete returns.
- Search covers title, date and transcript text. Do not promise participants
  unless they are searched.
- Right click on a card offers Open, Rename, Show in Finder and Delete…, in
  the header's order. Rename opens the call with its title in edit; Delete
  confirms over the list. No Delete for the call being recorded.
- Long press (or Command-click) on a card starts a multiple selection: clicks
  then check cards instead of opening them, a selection bar replaces the search
  with the count, Cancel and Delete…, which confirms once for all of them.
  Escape ends it. The call being recorded cannot be checked.
- Local retranscription creates a separate session
  (`native_transcription_source_session` in `metadata_json`). The list must show
  one row per call, not one per version.

## Call detail (screens 02)

- Header actions, in order: show in Finder, rename, delete. No delete for the
  call being recorded: Pause/Continue and Stop take its place there.
- Tabs: Summary, Transcript, Activity. Translation is not a tab.
- Side column "Dettagli": participants, transcription model, files that exist.
- Rename edits the title in place: Return saves, Escape cancels, an empty title
  restores the previous one.
- "‹ Calls" is a 28 pt high target, not just its glyphs. Clicking a turn's words
  seeks and plays; clicking its speaker name only renames, the row never takes
  that click.
- Delete confirms, then moves the call's files to the Trash and removes it from
  the list.
- "Regenerate summary" sits inside the Summary tab. It needs no confirmation
  (previous versions stay in `Recap-history`); show progress and disable it while
  running.

### Transcript tab

- Selector Originale / Entrambi / Italiano, only for translated calls. Single
  language views use compact turns: both languages put the Italian in the
  quieter voice under the original, Originale and Italiano keep one line.
- The selector reads the **Live translation**, so a translated segment joins the
  canonical turn of the Others it overlaps most; a segment over no such turn is
  not shown, while the artifact keeps it. Segment times count from the live
  runtime's own start, so each `live_translation_start` event carries that
  runtime's offset on the recording and turning translation on mid-call still
  lands on the right turns.
- One colour per speaker, shared by turns, audio timeline and the side column.
- Audio bar: play/pause, 10 s back and forward, timeline with speaker segments,
  speed. Clicking a turn seeks to it.
- The list follows playback. Manual scrolling stops following and shows
  "Torna al punto in ascolto".
- Without kept audio there is no audio bar and no cloud button; the status line
  reads "Audio non conservato".
- Clicking a speaker name renames it for the whole call, with calendar attendee
  suggestions when available. Giving two speakers the same name merges them.
- "Retranscribe in cloud" appears only when a cloud model is chosen, upload is allowed and
  audio exists (the automatic switch is not required). Its confirmation states what is sent, to whom and which model.

## Settings (screens 03–08)

- Pages: General, Permissions, Transcription, Live translation, AI summaries,
  Advanced (Cloud transcription, Activity and diagnostics as subpages).
- Permissions list necessary/optional and a status carried by icon shape and
  text. No summary banner on that page.
- Transcription holds model, languages, speakers, devices and "keep audio",
  which stays **on by default** because the audio player depends on it.
- "Change" opens the model sheet; the two Nemotron packages sit under
  experimental models. Do not claim certified accuracy.
- AI summaries is one page with two states (connected, not connected).
  Disconnect confirms.
- Cloud transcription: "transcribe automatically" is shown only after a model is
  chosen and upload is allowed.

## Live panel (screens 09)

- Header: state and elapsed time, direction, search, text size, close. Footer:
  pause and stop, away from close; stop asks for a second click.
- Speakers read "Altri" during the call.
- Missing language: no box, a crossed translation icon in the header that opens
  Settings, subtitle "Solo originale".
- Scrolling back stops auto-follow and shows "Torna al live".
- The magnifier opens a search row. Search covers the original and the
  translation, highlights matches and counts them ("1 di 2") with previous and
  next arrows.
- The panel never takes focus on its own. Clicking search takes keyboard focus;
  Escape or close returns it to the call app. Auto-follow stops while searching.
- Screen sharing exclusion is best effort: "Escluso dalla condivisione quando
  possibile".

## Menu bar and onboarding (screens 10–11)

- Menu: state header, recording controls, live translation, live panel, open,
  settings, quit. A missing required permission is the one highlighted entry.
- Removed from the menu: latest phrase, local queue, Activity and the archive /
  recovery submenu. Check that each recovery action still has a home before
  deleting it.
- Shortcuts are menu key equivalents, not global hotkeys. Live translation moves
  from Option-Command-L (today) to **Command-L**; Option-Command-L opens the
  live panel.
- Quitting while recording confirms, with Cancel as default, and drains audio
  before closing artifacts.
- Onboarding has three steps: welcome and privacy, permissions, live
  translation. The AI and "ready" steps are removed.

## Legacy cloud flow

Deprecated. It gets no UI in v2; per-call "regenerate summary" and "retranscribe
in cloud" on the current providers replace it, and spoken recap is dropped.
Because the switches disappear, **the upgrade must turn `cloud_recap` and
`recap_tts` off**, otherwise audio could keep leaving the Mac with no way to
stop it. Code removal comes later.

## New code (does not exist today)

| Capability | Note |
| --- | --- |
| Rename and delete a call | The archive is read-only in `src/macos/history.m`. Needs a write path through the storage layer. |
| Audio player synced with turns | No player exists. `utterances.start_ms` / `end_ms` provide timing. |
| Speaker rename and merge | `speakers.label` is unique per session and channel, so a merge reassigns utterances. |
| Search in the live panel | Includes the focus hand-off above. |
| Cloud retranscription of a chosen call | Local retranscription per call exists (`ascolto_retranscribe_enqueue`); the cloud action runs the AI worker for the call and registers its result on the same session. |
| Legacy switch migration | See above. |
| Quit confirmation | Extends `applicationShouldTerminate`. |

## Stages

Each stage builds, passes the related tests and is tried in the app before the
next one.

0. Sign the bundle with a stable identity; verify system audio and accessibility
   status (`CGPreflightScreenCaptureAccess` only reports the screen recording
   grant).
1. Shell, sidebar and Call list.
2. Call detail: Summary, Transcript (read only) and Activity.
3. Rename and delete.
4. Settings pages.
5. Audio player and follow-along.
6. Speaker rename, cloud retranscription.
7. Live panel.
8. Menu bar, quit confirmation, onboarding.
9. Legacy migration and removal. The migration ships no later than stage 4.

## Not designed yet

- Dark appearance for the main window (only the live panel has one).
- English copy; the page is Italian only.
- OpenAI sign-in and OpenCode plan variants of AI summaries.
- Experimental models subpage.
- Empty call list, loading and error states.
- Behavior below 1080×720.
