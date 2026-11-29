# macOS redesign implementation

The FigCraft page **Ascolto / Redesign proposal (macOS)** drove the shipped
macOS UI for the shell, onboarding, Calls, the live panel and Settings. The
newer **Ascolto / v2 (macOS)** page replaces Home with a two-destination shell
that opens on the searchable call list; see [ui-v2.md](ui-v2.md). This note
records what is implemented, where it lives and what remains.

## Implemented surfaces

| Board | Implementation |
| --- | --- |
| Foundations 1–3 | `src/macos/theme.{h,m}`: surface, ink, rule, status and live tokens, 4 px spacing, 10/14 pt radii, SF Pro scale. Dark variants keep the same semantics. |
| Onboarding 1–5 | `src/macos/onboarding.m`: 960×653 welcome, 1080×640 permission/listening/ready steps, 640×600 AI step, progress dashes, real TCC requests, live-translation switch, IT/EN toggle. |
| Calls 1–3 | `src/macos/calls.m`: large search field, one card per call grouped by day, setup banner and Settings badge while a required permission is missing, empty state. The v2 call detail has a header (date, time, duration, participants and language), Riassunto/Trascrizione/Attività tabs, a Dettagli column listing only files that exist, and summary regeneration inside Riassunto with progress while it runs. Activity copies diagnostics without audio or call text. A transcript speaker's name opens an inline editor with the call's calendar attendees as suggestions; the name applies to every turn, and giving another speaker the same name merges them without losing turns. Reads one row per call through `src/macos/history.m`; local retranscription versions stay inside their source call. |
| Live panel 1–2 | `src/macos/live_panel.m`: header with state, elapsed time, direction, text size and close; turns with `Altri`, large translation and small original; footer with pause and confirmed stop away from close; waiting, scrolled-back and missing-language states. Best-effort screen-sharing exclusion and stay-open preference. |
| Settings 1–4 | `src/macos/settings_pages.inc`: card layout for General, AI providers, Transcription, Live translation, Recording and Storage, with a second-level settings sidebar. Existing controls absent from the compact boards keep their own cards. |
| Menu bar 1 | `rebuildMenu` in `src/menubar_macos.m`: state header, start/stop, live translation, open window, latest phrase, local queue, Activity, settings, quit; archive and permission recovery in one submenu. |

The shared app window uses a transparent title bar and a full-size content view
(`src/macos/settings.m`), a 220 pt sidebar with two top-level destinations, Call
and Settings, and the settings pages indented while one of them is open. There is
no Home and no back link. Activity opens from Storage and the menu bar.
Call cards use a quiet rule border; hierarchy comes from surface tones.

## Copy and language

`src/macos/strings.m` holds the English source strings and Italian
translations, using the "tu" voice from the boards. The language follows the
system and can be pinned from General; the preference is stored in the app
domain (`uiLanguage`). `ASCOLTO_UI_LANGUAGE=it|en` pins the copy for previews
and tests.

## Preview and verification hooks

- `ASCOLTO_OPEN_SECTION=Call|General|…` opens a section on launch.
- `ASCOLTO_ONBOARDING_STEP=0…4` opens a wizard step.
- `ASCOLTO_SKIP_ONBOARDING=1` bypasses the first-run wizard.
- `ASCOLTO_UI_LANGUAGE=it|en` pins the copy.
- `make test-settings` renders every settings page plus the Call shell in
  light/dark and asserts both languages, the sidebar entries and the setup
  banner/badge. Previews compose the sidebar and page caches because AppKit does
  not cache the off-screen content view.
- `make test-history` asserts that the real window opens on Call, groups one card
  per call by day and searches title, date and transcript text (including local
  retranscription versions) on a temporary archive. It also writes the Italian
  Call list preview, composed from the sidebar and page caches, to
  `build/history-previews/call-list.png`.
- `make test-activity` and `make test-history` keep the window, Activity and
  archive regressions green.
- `make test-history` also renders the real live panel at 420×560 into
  `build/panel-previews/` for the active, scrolled-back, waiting,
  missing-language, stop-confirmation and dark states, so the design board can
  be compared without a real call. Preview files are not source artifacts.

## Open items

- Settings board controls without a backend are intentionally absent: open at
  login, the per-language installation list, the Bergamot model card, the space
  used figure and a separate live-panel auto-show switch.
- Some older strings stay English: local model descriptions and states, worker
  messages and confirmation alerts.
- The ready-step microphone level test is not implemented; the board's
  `Prova il microfono` card is intentionally absent.
- Bergamot fallback before macOS 26 and forcing a source language from the panel
  remain future work.
- Live speaker chips use `Altri` until post-call labels are available.
- The v2 live panel lives in `src/macos/live_panel.m` and is covered by
  `make test-history`: speakers read `Altri`, the translation is prominent over
  the original, scrolling back stops following with a `Torna al live` action,
  a missing language pack shows a header icon that opens Settings and keeps the
  original in a quieter body style, and showing the panel never makes it key.
  The panel opens at the medium text size (14/16/18 pt cycle) and follows the
  design palette in light and dark appearance.
- No real-microphone review of the redesigned surfaces has been recorded yet.
