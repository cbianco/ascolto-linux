# macOS redesign implementation

The FigCraft page **Ascolto / Redesign proposal (macOS)** now drives the shipped
macOS UI for the shell, onboarding, Home, Calls, the live panel and Settings. This note
records what is implemented, where it lives and what remains.

## Implemented surfaces

| Board | Implementation |
| --- | --- |
| Foundations 1–3 | `src/macos/theme.{h,m}`: surface, ink, rule, status and live tokens, 4 px spacing, 10/14 pt radii, SF Pro scale. Dark variants keep the same semantics. |
| Onboarding 1–5 | `src/macos/onboarding.m`: 960×653 welcome, 1080×640 permission/listening/ready steps, 640×600 AI step, progress dashes, real TCC requests, live-translation switch, IT/EN toggle. |
| Home 1–3 | `src/macos/home.m`: status hero, live translation card, last call, permissions, AI card. Reads copied snapshots only and reloads the latest call every 20 s off-main. |
| Calls 1–3 | `src/macos/calls.m`: searchable list, empty state, call detail with Recap/Transcript/Translation/Activity tabs. Reads the archive read-only through `src/macos/history.m`. |
| Live panel 1–2 | `AscoltoLivePanel` in `src/menubar_macos.m`: grouped turns (speaker chip, time, quiet original, prominent translation), status row, whole-call footer, text size, best-effort screen-sharing exclusion, stay-open preference. |
| Settings 1–4 | `src/macos/settings_pages.inc`: card layout for General, AI providers, Transcription, Live translation, Recording and Storage, with a second-level settings sidebar. Existing controls absent from the compact boards keep their own cards. |
| Menu bar 1 | `rebuildMenu` in `src/menubar_macos.m`: state header, start/stop, live translation, open window, latest phrase, local queue, Activity, settings, quit; archive and permission recovery in one submenu. |

The shared app window uses a transparent title bar and a full-size content view
(`src/macos/settings.m`), a 220 pt sidebar with two levels: Home, Calls and Settings, then the settings
categories with a way back to Home. Activity opens from Recording, Storage and
the menu bar.
Cards are borderless; hierarchy comes from surface tones.

## Copy and language

`src/macos/strings.m` holds the English source strings and Italian
translations, using the "tu" voice from the boards. The language follows the
system and can be pinned from General; the preference is stored in the app
domain (`uiLanguage`). `ASCOLTO_UI_LANGUAGE=it|en` pins the copy for previews
and tests.

## Preview and verification hooks

- `ASCOLTO_OPEN_SECTION=Home|Call|…` opens a section on launch.
- `ASCOLTO_ONBOARDING_STEP=0…4` opens a wizard step.
- `ASCOLTO_SKIP_ONBOARDING=1` bypasses the first-run wizard.
- `ASCOLTO_UI_LANGUAGE=it|en` pins the copy.
- `make test-settings` renders every settings page plus Home/Call in light/dark
  and asserts both languages and the sidebar entries. Previews compose the
  sidebar and page caches because AppKit does not cache the off-screen content
  view.
- `make test-activity` and `make test-history` keep the window, Activity and
  archive regressions green.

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
- No real-microphone review of the redesigned surfaces has been recorded yet.
