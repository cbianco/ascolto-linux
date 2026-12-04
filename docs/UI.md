# Native menu design

The approved FigCraft studies define a shared menu hierarchy for macOS and GNOME:

1. Session status and start/stop action.
2. Session details, including the active app and latest phrase.
3. Automatic monitoring and the platform's pause action.
4. Settings, with General, AI providers, Transcription, Recording and Storage.
5. Immediate monitoring shortcuts and archive access.
6. Transcript, folder, keyword, and quit actions.

The FigCraft file also carries a separate **Redesign proposal (macOS)** page and
the newer **Ascolto / v2 (macOS)** page. Its shell is implemented on macOS: one
shared window with a Call/Settings sidebar that opens on the searchable call
list, the first-run wizard, the floating live-translation panel, the settings
pages and the menu above. The Linux adapter still follows the earlier hierarchy.
See [the implemented redesign](design/redesign.md) for the mapped surfaces and
the copy left in English, and [the v2 behavior rules](design/ui-v2.md) for what
still has to change.

The panel uses the approved ear symbol while idle, the cupped-hand gesture with
an ear-mounted recording dot while recording, and ear badges for pause and saving.
Elapsed time stays inside the menu; the panel reserves one compact icon slot.
GNOME loads bundled symbolic SVGs from `assets/` through Ayatana AppIndicator's
icon theme path. Keep that directory beside the repository's `bin/` directory.
The desktop launcher artwork remains separate from the panel state symbols.

AppKit and GTK/GNOME own menu selection, font rendering, contrast, and light/dark
appearance. macOS adds a two-line session header; GNOME uses the native exported
menu status row. Permission dialogs remain owned by the operating system.

## Platform behavior

- macOS pauses the current recording, manual or automatic: the session stays
  open, incoming audio becomes equal-duration silence on both channels and
  resume continues the same call. Stop works while paused and the automatic end
  of a call still closes it. Pause is not persisted; the stored legacy
  monitoring-pause preference no longer keeps automatic start off. Audio is
  archived as stereo M4A. Optional Accessibility and Calendar actions live under
  session details. A missing call-audio permission is also exposed while recording.
- Linux pauses and resumes the current transcription. Its automatic-microphone
  setting remains a separate toggle. Audio is archived as separate FLAC channels;
  latest-session folder and spoken-recap generation actions remain available.
- Capture/session/settings actions use each adapter's serial background queue.
  Linux joins outstanding menu actions before final session teardown. Device
  enumeration runs in the background and exposes a default while loading.
- Saving is an explicit state, and new starts and recap actions stay unavailable
  until the current session finishes.

## Verification

On macOS, run `make test` and the opt-in `make test-capture` hardware check.
On Linux, run `make test`. With GTK 3, Ayatana AppIndicator, Xvfb, a session bus
and a GdkPixbuf SVG loader (`librsvg2-common` on Debian/Ubuntu) installed,
`make test-tray` exercises real GTK menu callbacks against the mock
capture backend. It checks selected settings, compact state icons, asynchronous
start/pause/resume/stop, and shutdown during a queued start. Xvfb verifies the
native GTK adapter, not a complete live GNOME Shell session.

## Settings and AI providers

The menu bar stays short: state header, recording controls, **Translate into Italian**
(Command-L), **Live transcript** (Option-Command-L), `Apri Ascolto`, Settings and
Quit; shortcuts work only while the menu is open, never globally. A missing
required permission is the highlighted entry. Quitting while recording asks
first, with Cancel as the default; the confirmed quit drains audio before closing
artifacts. Recovery actions live in the call detail and under Settings >
Advanced. One native app
window contains Call, General, Permissions, AI providers, Transcription, Live
translation, Recording, and Advanced. Advanced holds the custom keywords and two
breadcrumbed subpages: Cloud transcription and Activity & diagnostics for all
calls. Settings configure only: no Settings page acts on the latest session.
Menu shortcuts select a
section of that same window. Call is the landing section and there is no Home
destination; macOS remembers the last section while the window stays open.
`ASCOLTO_OPEN_SECTION` and `ASCOLTO_ONBOARDING_STEP`
open a section or wizard step for previews. The interface follows the system
language (Italian or English) and can be pinned from General. Permissions is its
own page: necessary and optional grants carry a status by icon shape and text,
and its missing required count matches the sidebar badge. General holds the
interface language, the call folder, automatic monitoring and the introduction.
Existing language, speaker, keywords, source-device and audio archive controls
remain available; the retired legacy cloud flow has no UI. Their labels are
still English pending the copy migration.

AI provider setup is shared by both native adapters through
`scripts/ai_providers.py`, with one JSON request on stdin and a sanitized JSON
result on stdout. Network, keyring prompts, OAuth, and model discovery never run
on the UI thread. API keys are masked, can be revealed temporarily, and are not
passed in process arguments. Replacements are verified before storage; a failed
metadata commit restores the previous key. Disconnect keeps local artifacts.

macOS uses Keychain Services. Linux uses libsecret and an unlocked Secret Service
keyring, normally provided by GNOME Keyring. Missing or locked storage produces
an actionable error; there is no plaintext fallback. The config-adjacent SQLite database contains preferences, model routing metadata,
opaque host identity, and account/client registrations. Former JSON/INI metadata
is adopted once with immutable backups. Credentials and retained OAuth
ID/access/refresh tokens live only in the OS store. A process lock serializes
settings changes, credential rotation, and recap requests. The persistence boundary is `ProviderManager.load/save`; native settings, custom
keywords and AI metadata use the same SQLite store. The secure-store namespace
continues to use the original canonical `ai-providers.json` path.

OpenCode Zen and Go keep distinct credentials. Connection verification reads the
[authenticated workspace configuration](https://opencode.ai/v2/docs/console/api/),
rather than treating the anonymous model endpoint as proof of key validity.
Model API families and base URLs come from the workspace catalog, with an HTTPS
OpenCode host allowlist. Go is intended for coding agents; the settings explain
that call-recap support must be confirmed with the provider. Ascolto sends an
honest app user agent and a stable per-call session identifier. It does not
impersonate a coding client. OpenRouter validates the key through its
[key endpoint](https://openrouter.ai/docs/api-reference/api-keys/get-current-key)
and loads text models from the provider catalog.

OpenAI uses the official
[Sign in with ChatGPT flow for local open-source apps](https://developers.openai.com/siwc/token-sharing-open-source/sign-in):
loopback callback, dynamic client registration, stable host identity, state,
PKCE S256, and signed ID-token validation of issuer, audience, expiry, and nonce.
Returning accounts keep their client registration. ID tokens remain in the
secure store and are omitted from browser launch URLs because some Linux
launchers expose URL arguments in process listings. Account model order and
display names come from the account-specific catalog. Text inference uses the
public Responses API with `store: false`, `stream: true`, and a required terminal
completion event. ChatGPT plan credentials never authorize audio transcription
or speech generation in Ascolto. The UI includes the official ChatGPT logo,
Continue with ChatGPT, first-use confirmation, account selection, usage access,
and disconnect/revocation recovery. Personal plan eligibility is determined by
OpenAI; the UI does not promise access for every account or workspace.

A verified connection alone does not enable recaps. The user chooses a model,
selects Use for recaps, and separately enables automatic recaps, which default
to off. Choosing the new provider workflow disables legacy automatic cloud
processing. Finishing a session sends only the existing local transcript through
the existing scrubber, including when audio archives are disabled. No audio
format conversion or speech API is involved. Each call folder keeps `transcript.md` and the latest final `recap.md` together.
`Audio/` contains recordings, `Data/` contains JSON/JSONL, and `Recap-history/`
retains immutable AI attempts. Storage provides a native folder chooser and
shortcuts to the latest call, transcript and recap. Changing the archive folder
applies to new calls and preserves existing references. Cloud transcript attempts
use `Data/Transcription-history/` inside the same call folder.
Provisional and final artifacts remain distinct; local Markdown, JSONL, M4A,
and FLAC remain intact. Truncated, failed,
or interrupted responses preserve an existing recap. There is no automatic
provider or legacy fallback.

`make recap-deps` installs Python dependencies. macOS packaging copies the
prepared environment into `Ascolto.app/Contents/Resources/python`, so an installed
app does not need the repository checkout to locate its dependencies. This local
bundle still uses the host Python installation referenced by the virtual
environment; it is not a standalone redistributable Python distribution. Rebuild
the bundle after dependency setup. Linux runs the workers and shared `ascolto_files.py` in place from the repository
`scripts/` directory; its desktop targets install launchers, not a separate Python
copy. It uses the executable-adjacent virtual environment, or system Python with
an actionable missing-dependency error.

Verification: `make test-ai` covers mock provider and OAuth contracts without
real credentials or paid requests. `make test-settings` renders every AppKit
category and provider profile in light/dark with fixture state and no network.
`make test-tray` covers GTK settings, saved keyword edits, serial session actions,
and light/dark PNG exports under Xvfb. Native preview files are written under
`build/settings-previews` and are not source artifacts. The official ChatGPT logo
assets in `assets/chatgpt-logo*.svg` come from the
[OpenAI sign-in button guidelines](https://developers.openai.com/siwc/website).

## Integrated task controls and storage feedback

The native Transcription page holds the model in use, call language, speaker
recognition, audio devices and audio retention. Clicking Change opens a modal sheet
to inspect all four model states (in use, download, downloading with progress/cancel,
and ready with use/remove). Whistle remains the included default; Whisper, Parakeet
and Qwen3 are optional verified downloads. Nemotron 3.5 Transcribe is grouped under
a separate collapsible experimental models section (36 GB+). Selecting a model
applies from the next call and immediately updates the displayed Model in use.

Transcription presents a dedicated OpenRouter transcription catalog, an explicit
saved MIC/SYS audio upload consent, and an independent post-call automatic
switch. These cloud controls live under Advanced > Cloud transcription; the
automatic switch appears only after a model is chosen and upload is allowed.
Saving a model without consent never authorizes audio upload. The execution plan
uses a calculated limit up to 4,096 requests and fails instead
of truncating a longer archive. The on-device engine choice stays independent of all cloud preferences.

Recovery has no latest-session shortcut in Settings. Advanced > Activity &
diagnostics lists all calls with retry, cancel and the diagnostic copy, and owns
the local transcription queue's state, cancel and resume actions. Per-call
recovery stays in the call detail. Manual
menu recap shortcuts open this same native workflow surface so failures and result
locations are visible. Cloud requests run in worker processes; closing the window
cancels its worker. Startup and status refresh fail orphaned jobs only after a
nonblocking session/task lock proves the original worker is gone. They do not
retry provider calls. A completed provisional job never suppresses final notes.

Native transcript storage errors appear in menu/settings snapshots, prevent
automatic AI work, and mark the session failed. Uncommitted turns remain queued
for retry within the running application; committed exports use a durable outbox.
Settings commit failures retain the previous config. GTK persists settings outside
the core mutex; menu callbacks and copied snapshots remain responsive with a
busy SQLite writer. AppKit continues to read only its separate copied snapshot.

## Settings: Live translation and AI summaries (macOS v2)

The **Live translation** settings page provides:
- A Translation section with a toggle to translate into Italian during calls and
  an explicit note that processing stays on the Mac with no cloud egress.
- A Live panel section with preferences that persist across sessions: segmented
  text size selection (Small / Medium / Large), best-effort screen-sharing
  exclusion, a toggle to keep the panel open when the call ends, and the status
  menu shortcut for opening the panel (⌥⌘L).

The **AI summaries** settings page provides:
- Service selection and two distinct connection states:
  - **Connected**: displays the service, an active connected indicator badge, a
    destructive Disconnect button, and a Summary configuration card (model popup,
    summary language popup, and an automatic summaries toggle).
  - **Disconnected**: displays the service, a not-connected indicator badge, a
    secure API key entry field saved in Keychain, an outbound documentation link
    to obtain an API key, and a Verify and connect action button.
- A confirmation modal sheet when disconnecting: explicitly warns the user that the
  stored key will be removed and automatic summaries disabled, while all existing
  transcripts and summaries remain preserved on disk. Confirming disconnect clears the
  credential and updates the view to the disconnected state; cancelling dismisses the
  sheet without changes.

Archive menu shortcuts use the newest readable ready local transcript from SQLite
on startup, including imported history and archives outside the current output
directory. Restoring these paths does not restore live recording counters. The
AppKit `make test-history` and GTK `make test-tray` regressions verify actual menu
actions after restart. GTK preview tests assert the official ChatGPT SVG exists
and decodes successfully, and select built-in Adwaita light/dark variants.

## Call list (macOS v2)

While a call is being recorded it is the first card of the list, under today's
heading: the title, a red dot with **In registrazione** and the elapsed time, a
pause button that acts on the first click (and becomes **Continua** while
paused), and a stop button that reads **Termina?** until a second click. The
card ignores the search filter, and the same session's archive row stays hidden
while it runs. The card reads the copied live snapshot and its actions go to the
same session queue as the menu; when the session ends the card disappears and
the call returns as a normal archive row. Pause keeps that session open and
replaces the paused interval with silence, so the recording card, menu and live
panel read the same state and resume (**Continua**) continues the call.
**Salvataggio…** replaces the time while the session is stopping.

After capture, the archive row says where the call is instead of what it will
have: **In attesa di trascrizione** while its post-call job waits,
**Trascrizione 42%** from the job's sealed sample count, then **Compressione
audio** while the audio archive is still pending. The same text ends the detail
header's meta line. The list reloads on transcription-queue changes and every
few seconds while a listed call is still processing. A call recorded in this run
of the bundled app posts a silent notification when transcription finishes and
the requested audio is ready. Transcription or audio-save failures have their
own notification. A successful retry can notify again. Clicking a notification
opens the call by ID, including calls outside the current search or page.

## Call detail (macOS v2)

Opening a call replaces the list with its header, the **Riassunto**,
**Trascrizione** and **Attività** tabs and the **Dettagli** column. The header
carries the title, date, start time, duration, participant count and the
language of the committed turns; the folder action shows the call in Finder.
The pencil edits the title in place: Return saves, Escape and an empty title
restore the previous one, and the archive keeps its file names. Delete asks for confirmation and groups the source call with its local transcription versions. The history queue checks active writers, removes the database rows and records the owned files to move in one transaction. It then moves the files to the system Trash. Reopening Calls retries outstanding moves, and a retry button lists any remaining paths in its tooltip. A folder moves as a unit only when its contents belong to the deleted call.
Dettagli lists participants, the transcription model and only the files that
exist on disk, so a deleted artifact never appears. Each file name is a link
in the accent colour with its full path as the tooltip; a click opens it in its
default app. The transcript tab renders
the committed turns in time order, each with a speaker avatar, name and start
time; a speaker keeps one pastel colour across turns and the Dettagli column.
Archives without committed rows still show their saved Markdown.
Call images sit between the turns at their offset as a thumbnail 240 pt wide
that keeps the picture's proportions, with its time, in every view mode and transcript version; a click opens
Quick Look, the hover × or right-click Rimuovi removes the call's copy after a
confirmation. Images dropped from the Finder go to their capture time when it
falls inside the call, otherwise to the drop point; dragging a thumbnail moves
it, with a dashed placeholder between turns, and it takes the start of the turn
that follows. ⌘V pastes the clipboard image at the moment it was copied during
the call, else at the player position. During a call `image_capture.m` adds
screenshots (Spotlight, with a 15 s tail after the end) and clipboard images,
outside pauses, and posts a grouped notification with the thumbnail whose click
opens the call on the Transcript tab scrolled to the image; three switches under
Trascrizione › Immagini control them. The switches take effect at the start of
the next call. During capture, each switch also shows the current call's setting.
After the call a turn is corrected in
place by double-click or right-click Correggi (Return saves, Shift-Return breaks
the line, Escape cancels); Sposta a parlante and the speaker editor's "Solo
questo turno" move one turn, also to a new speaker; Cronologia lists every step
with Ripristina, and a corrected turn shows "corretto" with the last author. The
Summary tab says when corrections are newer than the summary, a corrected turn's
translation is dimmed, and the retranscription sheet says corrections stay in
the current version. A call
retranscribed on this Mac opens on its newest completed version and a menu at
the head of the tab lists **Prima trascrizione** and every completed version by
model and time; picking one reloads its turns, speakers, language and model,
and a speaker rename applies to the version on screen. Opening another call
returns to the newest version. A translated
call offers **Originale**, **Entrambi** and **Italiano**; Entrambi puts the
Italian in a quieter line under the original, the single-language views keep one
line per turn. The selector reads the **Live translation** artifact, so a
segment joins the canonical turn on its channel with the greatest time overlap.
Historical events without a channel use system audio. A segment with no matching
turn stays in the artifact. Segment times count from the live runtime's start.
The artifact's start events record that runtime's offset on the
recording. Clicking a speaker name opens a small editor over the transcript,
prefilled with the readable name and suggesting the call's calendar attendees;
Return saves the name for every turn of that call and Escape cancels. Giving
two speakers on the same channel the same readable name merges them: their
utterances move to the kept speaker before the other row is removed, so no turn
is lost. Both writes run on the history queue through
`ascolto_storage_speaker_rename`. A call without
kept audio shows a quiet **Audio non conservato** note in place of the audio
bar and the cloud action. Calls with kept audio play from that bar:
play/pause, ten second skips, a timeline whose segments carry the speaker
colours, and the speed. Clicking a turn seeks there and plays it; the playing
turn takes a soft green fill and the list keeps it in view. Scrolling the list
stops that follow and offers **Torna al punto in ascolto**. Playback runs from
`src/macos/player.m`, whose only substitute is the audio output: tests set
`ASCOLTO_SILENT_AUDIO=1` to keep the same timeline on the wall clock without
opening a device. The summary tab renders the saved recap Markdown
with Italian section names and keeps its timing citations in the file;
**Rigenera riassunto** runs the AI worker for that session in the background,
shows progress and cannot run twice at once. Activity summarises recording,
transcription, live translation and summary. Its **Trascrizione** row reads the
`native_transcription_jobs` state of the call and of its retranscription
versions: a completed call offers **Ritrascrivi sul Mac**, a queued or running
version reads **In coda** / **In corso** with its model and no action, and a
failed version reads **Non riuscita** with the recorded reason and **Riprova**.
Both actions open the same sheet (model, **8 bit / 16 bit** only for the
Nemotron family, language) with **Gestisci modelli**, **Annulla** and
**Ritrascrivi**. The real enqueue decodes the kept M4A off the main thread,
adds a separate transcript version and a durable job, and never changes the
saved model or the previous transcript and audio. While Advanced > Cloud
transcription has a model and upload consent and the call kept its audio, the transcript
header also offers **Ritrascrivi nel cloud**. It confirms first, naming what
is sent (microphone and call audio with the call's duration), to whom (the
provider) and with which model; **Annulla** closes it and sends nothing. The
confirmed run starts the AI worker for that session in the background, so the
result registers on the same call in `Data/Transcription-history/` and shows
under the canonical turns as a **Trascrizione cloud** section with its model;
it never becomes a second call and the local transcript is not replaced.

The header of every tab carries an overflow button (three vertical dots) left of
the folder action, with tooltip and accessibility label. Its **Copia
diagnostica** item states that the report carries no audio or call text; after
copying, **Diagnostica copiata** appears near the button and removes itself.
The Activity tab has no copy button and no footnote any more.
`src/macos/history.m` loads these facts and the bounded file previews off the UI
thread when the detail opens.

## Activity and diagnostics

The **Activity & diagnostics** section opens inside the shared app window from
Advanced > Activity & diagnostics (board 08b). On macOS, it displays a single
card list of all calls showing the latest operation (summary, transcription, or
translation), relative timestamp, status (Completed, In progress, Failed), and
action buttons (Retry for failed operations, Cancel for running work). Call
titles arrive with the worker snapshot, so the list never opens the archive on
the main thread. **Riprova** on a failed transcription opens that call's local
model, precision and language choice; it never sends the snapshot's
`retry_request`, which is always a recap request. A failed summary still retries
through that request under its configured provider and model. Below the card,
**Copia diagnostica** copies technical details, attempts, error codes, and
configuration for all calls, containing no audio, call text or titles. The
legacy two-pane activity view with Overview, Technical details, and Attempts
tabs has been retired on macOS.

Requests, polling and cancellation run independently in the background. Safe
metadata is previewed inline before copying, without captured content or credentials.
Neither the activity view nor its copy action creates an additional app window.
The macOS window supports native resizing, zoom and full screen. Its sidebar
stays anchored while Activity uses the available space; fixed-width settings
forms remain readable and scroll in compact windows instead of clipping.
While the macOS window is open, Ascolto appears in the Dock and Command-Tab,
including after switching apps or minimizing. Dock reopen restores that same
window. Closing it returns Ascolto to menu-bar-only operation.
See [the implemented design](design/activity-diagnostics.md) for state semantics,
privacy boundaries, cancellation limits and verification.

## macOS post-call local queue

The recording header describes audio capture and makes clear that transcription
runs after the call. A separate local-queue submenu shows copied progress,
queued/failed counts and Cancel/Resume actions. Model preparation never disables
recording controls in this mode. Recording settings distinguish temporary PCM
(required until processing succeeds) from retention of the final compressed
archive. The Linux live UI retains its native behavior.

Historical macOS calls expose **Ritrascrivi sul Mac** in the call detail's
Activity tab, and **Riprova** when a version failed. The sheet offers the
installed models, **8 bit / 16 bit** only for the Nemotron family, the saved
language, **Gestisci modelli**, **Annulla** and **Ritrascrivi**. It explains that
the new transcription joins the queue while the previous one and the original
audio are kept, and that the choice does not change the model for future calls.
A call without kept M4A audio has no action. Preparation/decode runs off-main;
closing the window cancels only uncommitted preparation, while committed jobs
stay in the queue.

Nemotron is one model card with a native **8 bit / 16 bit** selector.
The selector only changes which package is displayed. State, size, download,
cancel, removal and explicit Use model follow that variant. The saved model
stays separate. Activity's retranscription sheet groups the family similarly,
with unavailable variants disabled and Manage models available.
