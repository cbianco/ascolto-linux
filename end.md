# Live transcription and translation on macOS

The floating panel shows original microphone and system-audio turns during calls. Apple Translation adds optional Italian text.

## What works

- Each channel detects completed turns and transcribes them with Whistle. When
  enabled, Apple Translation translates the text into Italian on the Mac.
- The panel is a non-activating floating `NSPanel` with a scrollable caption
  history. It stays open after stop and reports translation failures without
  stopping capture or post-call transcription.
- In the open status menu, **Command-L** toggles **Translate into Italian**.
  **Option-Command-L** opens **Live transcript**. Original captions remain
  available when translation is off.
- Each call writes:

  ```text
  <call>/Live-translation/live-translation.jsonl
  <call>/Live-translation/live-translation.md
  ```

  The JSONL starts with `live_translation_start`, then one
  `live_translation` record per turn with original text, language, translation
  status and target language. The Markdown file is a readable view.
- Capture stays independent: the live queue is bounded and drops only live
  samples when it falls behind. Dropped audio is counted and shown as a delayed
  status; canonical PCM, archives and the post-call job are unaffected.
- Whistle access is serialized with a dedicated ASR lock. Live callbacks do not
  take the session lock, so stop and UI reads do not deadlock.

## How to test by hand

1. Build and launch the app:

   ```sh
   make run
   ```

2. Start or join a call with English system audio.
3. Open the status menu and press **Option-Command-L** to show the transcript.
4. Open the status menu and press **Command-L** to enable Italian translation.
   Toggle it off and check that original captions continue on both channels.
5. Stop the call and inspect the two files in its `Live-translation/` folder.

The Apple Translation helper requires macOS 26 with English and Italian
language packs installed. If the helper is unavailable, the original text is
still captured and the translation status is `unavailable`.

## Architecture

```text
MIC/SYS PCM -> capture consumer -> canonical PCM files and post-call job
                 |
                 +-> bounded queue per channel -> live worker
                                             |-> VAD turn
                                             |-> Whistle ASR
                                             |-> sentence splitter
                                             +-> Apple Translation helper
                                                   |-> floating panel
                                                   +-> Live-translation/*.jsonl + .md
```

The core primitives live in `include/ascolto/live_translation.h` and
`src/live_translation.c`. The app runtime is `src/macos/live_runtime.c`; the
helper transport is `src/macos/translation.c`; the menu and panel are in
`src/menubar_macos.m`.

## Verification recorded for the original v1 implementation

The following results describe the original SYS-only MVP. Current build and test commands are documented in [Development](docs/DEVELOPMENT.md).

- `make test-live-translation` — 333 deterministic checks for VAD, queue,
  sentence splitting, pipeline, worker drain and overflow.
- `make test-live-runtime` — real Whistle model + Apple Translation helper on
  the English fixture; JSONL/Markdown schema and `status=ok` verified.
- `make test-translation` — helper status, translation, JSON quoting and
  same-language rejection.
- `make test-settings`, `make test-deferred`, `make test-echo`,
  `make test-retranscribe`, `make test-startup-guard`, `make test-portable`,
  `make test-history`.
- `./bin/ascolto-regression`, `./bin/ascolto-control-test`, menu smoke test.

`make test` still stops at two pre-existing harness failures unrelated to this
work:

- `Voiceprints separate speakers (Alice-Alice=0.83, Rocko-Rocko=0.94, Alice-Rocko=0.58)`
- `Original MIC/SYS audio retains recognized dialogue content (2 model chunks)`

Both fail on the previous commit as well.

## Original v1 review

Standards: no hard violations found. C11, `-Wall -Wextra`, no new warnings,
explicit ownership and lock boundaries, and the capture/post-call invariants are
preserved. The main judgement call is that live audio is best-effort by design:
overflow drops live samples and reports the delay instead of blocking capture.

Spec: the live translation path, floating panel, menu toggle and artifact are
implemented. The following items remain outside this MVP:

- Italian/English UI localization and the complete FigCraft redesign.
- Settings UI for live translation; the menu toggle is the current control.
- Final speaker relabeling; live captions use `Altri`.
- Pause/resume events in the artifact.
- Bergamot fallback for macOS versions before 26.
- Screen-share exclusion for the panel.
- A real-microphone, real-call quality review.

These are tracked in `docs/design/live-translation.md` and the redesign page in
`docs/design/ascolto.figcraft`.
