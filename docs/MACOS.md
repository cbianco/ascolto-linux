# macOS implementation rules

These rules apply to the CoreAudio/AppKit backend. Keep Linux PipeWire/GNOME
behavior at its native boundary; see [ARCHITECTURE.md](ARCHITECTURE.md).

## Capture and archives

Production capture records paired raw PCM without loading or invoking a speech
model. A separate persistent worker transcribes after the call and pauses between
segments when another call starts. See [post-call transcription](design/post-call-transcription.md).
Temporary audio is mandatory until successful transcription; `save_audio` controls
retention of the compressed final archive. Failed/cancelled jobs retain sources.

1. **Never use `ScreenCaptureKit` for `SYS` audio**: it triggers the macOS purple screen-sharing menu bar indicator and spawns `replayd`. Always use CoreAudio `CATapDescription` + `AudioHardwareCreateProcessTap`. The tap runs on a private aggregate whose main sub-device is the default output, and that sub-device lists its own input buffers before the tap: always read the last input buffer (the tap), never `mBuffers[0]`, because a headset adds its microphone buffers, even mid-call. Resample from the aggregate's nominal rate and follow its changes, because a headset in call mode can run at 8, 16 or 24 kHz while the tap format still reports 48 kHz. There is no `SYS` device setting on macOS: `SYS` always comes from the tap, and a stored legacy `sys_device_ref` is reset to `default` at load.
2. **Call start/end detection**: do not rely on `kAudioDevicePropertyDeviceIsRunningSomewhere` while `Ascolto` is recording (it stays `true` because `Ascolto` itself holds the mic open). Always use `ascolto_macos_query_audio_apps()`, which checks `kAudioProcessPropertyIsRunningInput` excluding `getpid()` and system daemons (`CoreSpeech`, `replayd`, `audiomxd`, `controlcenter`).
3. **Model authority and acoustic echo**: preserve original MIC/SYS capture and archives. New post-call jobs cancel speaker bleed on a working MIC copy using SYS as the reference; SYS remains original. The native canceller continuously adapts, falls back to original MIC when it cannot demonstrate echo removal, and drains its internal delay without shifting the timeline. Never select speech by RMS, discard short intervals, or reject model text. Requests remain contiguous and bounded to 30 seconds; final partial requests always flush. Preserve every nonempty model response, including greetings, repetitions and possible model errors. The live transcript runs the same canceller on its own MIC lane (live captions and the Whisper turbo history) one 20 ms block behind, pairing each MIC block with the SYS block fed just before it; the first remote phrase of a call can still leak while it adapts. Harnesses that bypass the live runtime and in-flight version-2 jobs retain their original-audio path. See [post-call processing](design/post-call-transcription.md) for limits and checkpoint compatibility.
4. **macOS `.app` bundle environment**: `open bin/Ascolto.app` runs with `cwd=/` and `PATH=/usr/bin:/bin`. Always resolve model paths via `_NSGetExecutablePath` and prepend `/opt/homebrew/bin:/usr/local/bin` to `PATH` when invoking `ffmpeg`.
5. **Call artifacts (`~/Documents/Ascolto/`)**: each new call owns a timestamped/title-based folder with `transcript.md`, `Data/transcript.jsonl`, `recap.md`, and, when audio is retained, `Audio/microphone.m4a` (MIC) and `Audio/call.m4a` (SYS): 24kbps AAC mono 16kHz each (~21 MB/hour together), written by one ffmpeg pass that pads a shorter or empty recovered channel to the longer channel’s length, and registered as the `audio_mic_flac` / `audio_sys_flac` artifacts (per-channel kinds whatever the codec). They are the source for playback, which mixes both to mono in both ears, retranscription, which pads the shorter side with silence, and AI workflows. Calls recorded before this keep one `Audio/recording.m4a` (48kbps AAC stereo: `Left=MIC`, `Right=SYS`, artifact `audio_m4a`) that every reader still accepts and the player also centres. Compression verifies the native decoder can read both mono files through their final sample before deleting the raw capture. A completed pair supersedes an older pending stereo reservation. A failed compression is visible in the Calls list and the completion notification. The files appear only after post-call transcription; during the call the raw channels are the hidden `Audio/.mic.f32` and `Audio/.sys.f32`.

## UI and lifecycle

- Launch as a menu-bar accessory. Presenting the shared app window promotes the
  app to regular activation so the Dock and Command-Tab can restore it. Keep
  that policy while inactive, hidden or minimized; return to accessory mode only
  when the window closes. Dock reopen restores the same window and section.
- Session actions and capture shutdown run on the serial background action queue.
  Never wait for CoreAudio startup, draining or metadata queries on the UI thread;
  use monitor-cached metadata when opening a session.
- UI reads use `ascolto_live_app_read_snapshot()`, holding its mutex only to copy.
  Never acquire the ASR/session mutex from UI code.
- A committed STOPPING transition completes its generation despite preference
  changes. Duplicate stops wait on `session_cond`; new starts return busy until
  completion.
- Pause is a state of the open session, never a persisted preference: the
  controller replaces incoming PCM with equal-duration silence on both channels,
  keeps `RECORDING`, and resumes the same call. Stop drains while paused and the
  automatic end of a call still closes the session. A stored legacy monitoring
  pause is ignored by automatic start.
- Query device inventory on its dedicated background queue. The main thread owns
  an immutable cache; `rebuildMenu` never calls CoreAudio directly.
- Action completion and timers use common run-loop modes, including menu tracking.
- Stop the owner-only control socket off-main before freeing the app. STATUS reads
  snapshots; mutations use the menu action queue.
- Diagnostics contain no PCM, transcripts, application titles or calendar details.
  Write asynchronously beside the configuration, rotating at startup above 2 MiB.
  No diagnostic file I/O runs on the UI thread after initialization.
- Permission actions must invoke the native TCC request before deep-linking;
  opening a Privacy pane alone creates no record and shows no prompt. Query
  state without prompting for the Settings labels and disable rows already
  allowed. Ad-hoc bundles cannot prompt for Screen & System Audio Recording:
  sign with a stable identity for the normal flow, or add the app manually.
  Grants are bound to the signing identity, so ad-hoc rebuilds can prompt again.
  The call-audio action starts and stops a private Core Audio aggregate device.
  Its permission check discards incoming buffers. Settings reports a confirmed
  audio-only grant after the recording consumer observes system audio from the
  tap. Silence leaves the status undetermined. Reading Settings does not start
  a tap. [Apple's audio tap sample](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps)

## Source boundaries

- `include/ascolto.h`: central API and state.
- `capture_macos.c` / `mic_monitor.c`: capture, device inventory and call metadata.
- `live_session.c`: lifecycle, complete-audio request assembly and ASR orchestration.
- `macos/transcript.c`: live transcript and raw-audio resources.
- `macos/recap.c`: background compression, atomic publication and optional worker
  launch using argument-based spawning; shutdown waits off-main. Retain originals.
- `macos/whistle_engine.c` / `macos/diarizer.c`: native engine and speaker identity.
  Keep their contracts separate from the Linux files at the original source paths.
- `menubar_macos.m` / `macos/live_panel.m` / `macos/live_text.m` / `macos/settings.m` / `macos/player.m` / `app_main.c`: native UI, floating live panel, the shared live turn model, call transcript playback and bundle startup.
- `Makefile.macos`: `build/macos` objects, header dependencies and separate app/offline
  source lists. Offline harness and room synthesis stay out of the shipped app.

Paths above are relative to `src/` unless otherwise specified. Shared modules and
Linux responsibilities are mapped in [ARCHITECTURE.md](ARCHITECTURE.md); SQLite
commit/export boundaries are defined in [DATABASE.md](DATABASE.md).
