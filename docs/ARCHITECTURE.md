# Architecture

Ascolto has native Linux and macOS applications with a small portable audio core.
Keep native capture, UI, configuration and archive formats at their platform
boundaries. Linux source paths remain compatible with upstream merges. The
integration history and algorithm comparison are in [INTEGRATION.md](INTEGRATION.md).

## Data flow

The shipped macOS app uses [native post-call transcription](design/post-call-transcription.md):
capture writes paired PCM independently of inference, then a durable serial worker
replays it through the processing stages below. The model is loaded only for
queued work. Linux and live/offline regression harnesses retain their existing
native orchestration.

```text
Native MIC/SYS capture
    -> timestamped paired PCM queue
    -> one audio consumer (SYS before MIC)
    -> complete, contiguous audio requests (at most 30 seconds)
    -> selected in-process local ASR + Whistle speaker embeddings
    -> native speaker identification
    -> committed SQLite transcript + Markdown/JSONL export
    -> optional text recap from local transcript
    -> optional audio archive, then separately opted-in cloud STT/legacy worker
```

Both channels carry 16 kHz mono float PCM. A processing frame contains 320 samples
(20 ms). Capture producers enqueue samples; they never run speech recognition.
The queue retains startup offsets, pads missing channels after a bounded wait,
and represents overflow as equal-duration silence on both channels. Pause is
recorded on that sample timeline rather than on the current flag: the enqueue
path stays unchanged, and the consumer replaces exactly the paused interval with
equal-duration silence on both channels whenever it drains, including after a
resume or a stop. The session stays open, files and transcript times keep one
timeline and no paused audio reaches transcription or live translation.
Stopping capture drains every queued sample before transcript/audio resources close.

## Portable modules

- `audio_types.h`: sample rate, frame size, channel identity and naming.
- `capture_buffer.c`: paired sample timeline, padding and overflow accounting.
- `audio_queue.c`: threaded paired consumer used by the Linux backend.
- `audio_processing.c`: RMS telemetry and bounded, lossless audio request assembly.
  Both controllers preserve the full timeline, including silence and quiet speech.
  No energy gate or lexical/hallucination filter discards input or model text.
- `echo.c`: native SpeexDSP acoustic echo cancellation on the working MIC copy and on the live MIC lane
  of new macOS post-call jobs. SYS and source archives stay original. Internal
  latency is drained and compensated, preserving exact sample counts. Live Linux
  and macOS harness paths retain original PCM.
- `deferred_store.c` and `macos/deferred.c`: persistent post-call jobs, checkpoints,
  cancellation, recovery and copied worker progress. macOS production capture
  bypasses ASR; replay uses the same complete-audio request assembly and diarizer.
- `local_stt.c` / `local_stt/`: copied model catalog state, background verified
  downloads, session-frozen engine selection and isolated native adapters. See
  [LOCAL_STT.md](LOCAL_STT.md).
- `filesystem.c`: directory and parent-directory creation.
- `database.c` / `storage.c`: native settings, committed recording data, copied
  pending turns, transcript exports and durable outbox.
- `scripts/ascolto_database.py` / `ascolto_runtime.py`: shared schema, legacy
  adoption/recovery and AI settings/catalog/job writes.
- `scripts/ai_providers.py` / `ai_workflows.py`: secure credentials/provider calls
  and independently selected text recap/cloud transcription tasks.
- `scripts/ascolto_files.py`: durable owner-only text publication for Python workers.
- `scripts/ascolto_job_diagnostics.py`: bounded, content-free per-attempt progress,
  validation locations and safe provider error metadata shared by both native UIs.
- `scripts/recap.py`: optional cloud transcription, recap and TTS. It adapts Linux
  FLAC folders and macOS stereo M4A archives without replacing local artifacts.

## Native responsibilities

| Responsibility | Linux | macOS |
| --- | --- | --- |
| Startup | `main.c` | `app_main.c` |
| Lifecycle and processing | `core.c` | `live_session.c` |
| Capture and monitoring | `audio_backend.c` | `capture_macos.c`, `mic_monitor.c` |
| Transcript writing | `core.c` | `macos/transcript.c` |
| Audio archive and recap launch | `audio_recorder.c`, `recap.c` | `macos/recap.c` |
| Control protocol | `control.c` | `macos/control.m` |
| Socket transport and telemetry | `observability.c` | `macos/control.m`, `diagnostics.c` |
| UI | `tray_ui.c` | `menubar_macos.m`, `macos/live_panel.m`, `macos/live_text.m` |
| Call history and transcript playback | — (Linux keeps its live UI) | `macos/calls.m`, `macos/history.m`, `macos/player.m` |
| Settings UI and adapters | `linux/settings.inc`, `types_config.c` | `macos/settings.m`, `config.c` |
| Engine and diarization | `whistle_engine.c`, `diarizer.c` | Corresponding files under `macos/` |

The engine/diarizer API families have colliding names and different contracts;
they are not linked into one binary. Their numerical representations, thresholds,
word timing support and ownership rules are preserved. Likewise, pause semantics,
device identifiers, transcript schemas and archive codecs remain native.

On macOS the controller owns lifecycle state; its `files` member groups the
resources owned by the transcript writer. Only the controller changes recording
state. The transcript writer closes files and schedules archive finalization.
UI and CLI mutations share the menu's serial action queue. CoreAudio monitoring
remains independent and uses the controller's synchronized entry points.

## Concurrency invariants

- Audio processing is serialized. No UI read waits on the ASR processing lock.
- macOS UI/status reads copy a snapshot under a dedicated short-held mutex.
- A committed STOPPING transition completes its generation even if preferences
  change. Duplicate stops wait; a new start returns busy until draining finishes.
- Stop/join operations release the controller mutex before waiting for capture.
- Device inventory and call metadata queries run off the UI thread. AppKit owns
  an immutable device cache, and menu construction reads only that cache.
- Menu action completion and timers use common run-loop modes.
- Compression publishes completed archives atomically. Shutdown waits for archive
  jobs off the UI thread. Text recap needs committed text, including without
  audio saving; cloud STT needs a ready original archive and separate upload opt-in.

## Offline tools and verification

`offline.h` contains WAV, simulated-monitor, acoustic inspection and report
contracts. `session.c` supports simulation and archive reprocessing, forwarding
each channel's samples and recorded offsets without heuristic drift alignment.

The macOS app excludes WAV utilities, the simulated monitor, offline session/VAD,
acoustic rooms and the deterministic queue verifier. The harness links these
modules explicitly. Linux keeps its mock/inspection CLI commands available.

Use `make test`, `make test-portable`, `make test-integration`, `make test-ai`,
`make test-recap`, and
`make compare-diarizers` for the relevant suites. `make test-capture` is the
separate opt-in hardware check. Acoustic fixtures and mocked text hints verify
pipeline behavior; they do not establish recognition accuracy on arbitrary calls.

`GNUmakefile` selects the native makefile. macOS shares compiled objects under
`build/macos`, tracks headers and makefile changes, and packages the bundle only
when an input changes. Linux retains its native object build. Use distinct
checkouts when sharing a filesystem between operating systems.
