# Development commands

`GNUmakefile` selects `Makefile` on Linux and `Makefile.macos` on macOS.
The commands below describe macOS verification and tooling.

- `make test`: builds everything, runs all 10 test suites (`./bin/ascolto-harness test`, 19 checks), including eight acoustic rooms and capture queue/original-audio verification, plus four concurrency/timeline regressions (`./bin/ascolto-regression`), portable queue/complete-audio checks, CLI/socket/archive regressions (`./bin/ascolto-control-test`), and the UI smoke test (`./bin/ascolto --smoke-test`). CoreAudio checks and fixture synthesis require access to macOS services outside a restricted sandbox.
- `make test-live-runtime` feeds the same English clip to the microphone and system-audio workers, runs Whistle locally and checks both original captions with a deterministic translator. It also checks concurrent publication, expired refinement windows, translation toggles, archive failures and final Markdown order. Make generates the clip with the macOS speech service on a fresh checkout.
- `make test-translation` exercises the installed and missing language-pack responses with an offline helper. It also runs the Apple helper when the SDK supports it. The on-device translation check prints a skip when the English-to-Italian pack is unavailable.
- `make room-bench`: exercises the production live pipeline with deterministic headphones, speaker bleed, quiet replies, local interruptions, irregular callback sizes, long turns, and three remote speakers. Writes input WAVs, transcripts, and `tests/room-results/metrics.jsonl`; fails on altered PCM, processing errors or incomplete audio timelines.
  Keyword recovery, extra MIC text and speaker counts are reported observations:
  the model receives speaker playback unchanged, and each audio request can
  contain several speakers. Model recognition errors do not become transport
  failures or application text filters.
- `make test-capture`: opt-in real microphone verification using the actual menu start/stop actions and temporary artifacts. Covers three consecutive manual sessions, a five-second hardware startup delay, and a five-second device-inventory query. One case runs the system tap over an input-capable sub-device (`ASCOLTO_CAPTURE_TEST_TAP_SUBDEVICE_UID`) while a system sound plays, and checks that the sound, not the sub-device microphone, reaches the system channel; another starts from a stored legacy `sys_device_id` and checks the same while the database resets `sys_device_ref` to `default`. Checks menu construction within 100ms, action completion during menu tracking, cache population, responsive timers, and stop actions within 100ms. Requires microphone permission; single-session runs have an 18-second timeout and the three-session run has a 32-second timeout.
- `make test-permissions`: opt-in verification that the Microphone and call
  audio actions ask macOS for access instead of only opening System Settings.
  It drives the real menu actions and checks `tccd` logs; the app quits after a
  few seconds, dismissing unanswered prompts. An explicit grant passes directly.
  An undetermined state requires a matching, non-preflight TCC request for
  the app. A screen capture request cannot satisfy the call audio check.
  `make test-permission-states` exercises these rules using offline logs.
- `make run`: packages, signs with `CODESIGN_IDENTITY` (ad-hoc `-` by
  default), and launches `bin/Ascolto.app`.
  Use `make run CODESIGN_IDENTITY="Developer ID Application: Name (TEAMID)"`
  for normal permission prompts, or put `CODESIGN_IDENTITY = …` in the
  untracked `Makefile.local` so every build uses it. macOS refuses to prompt ad-hoc builds for
  Screen & System Audio Recording, and ad-hoc grants are tied to the binary
  hash, so every rebuild can prompt again. With ad-hoc builds, add the app
  manually with `+` in System Settings > Privacy & Security > Screen & System
  Audio Recording. Never keep two copies with the same bundle identifier: TCC
  resolves one registered path and the others fail code validation.
- `./bin/ascolto-harness probe-macos`: inspects CoreAudio devices, active `IN`/`OUT` apps, and `Accessibility`/`Calendar` permissions.
- `./bin/ascolto-harness simulate --mic <wav> --sys <wav> --lang it`: simulates a dual-channel call offline.
- `./bin/ascolto-harness reprocess <call.m4a> --lang it`: splits and re-transcribes a saved stereo `.m4a` call archive (`Ch1=MIC`, `Ch2=SYS`).


For shared persistence and AI checks, see [DATABASE.md](DATABASE.md) and
[AI_WORKFLOWS.md](AI_WORKFLOWS.md). Synthetic tests do not establish real-call
transcription or speaker accuracy.

`make test-portable` also compiles the Linux core on either host and instruments
model/output boundaries to verify exact PCM, sub-millisecond final fragments,
empty responses and error propagation through the actual consumer. This does not
replace a Linux build or physical PipeWire verification.

## Optional native speech engines

Default native builds prepare all five optional in-process adapters through
`make local-stt-deps`; this builds pinned C/C++ sources and never downloads optional weights.
The build requires Git, CMake 3.26+ and a C/C++ compiler. Linux also requires libcurl,
OpenSSL and OpenBLAS development packages (`libcurl4-openssl-dev libssl-dev
libopenblas-dev` on Debian/Ubuntu). macOS uses system libcurl, CommonCrypto,
Accelerate and Metal. The app bundle copies the adapters and license notices; it
has no Homebrew runtime dependency. `WITH_LOCAL_STT=0` builds the baseline without
preparing optional runtimes; missing adapters appear unavailable without changing
the saved model choice.

`make test-local-stt` checks synthetic download, cancellation, integrity, explicit
selection, active-model removal protection, missing-model errors and cloud
preference independence without network or speech weights. `make test-settings`
renders catalog/download/retry/recording/unsupported/cloud states in light/dark,
plus the redesigned Call shell in both appearances and both languages. Italian
previews of Advanced, Cloud transcription, the local queue recovery and the
Activity subpage are written to `build/settings-previews/`.
Preview hooks: `ASCOLTO_UI_LANGUAGE=it|en` pins the copy,
`ASCOLTO_OPEN_SECTION=<section>` opens a window section on launch,
`ASCOLTO_ONBOARDING_STEP=0…2` opens a wizard step and
`ASCOLTO_SKIP_ONBOARDING=1` bypasses the first-run wizard. See
[the redesign implementation](design/redesign.md).
`make test-history` also writes PNG previews of the 3-step onboarding wizard at
1080×720 to `build/onboarding-previews/`, and the real live panel at 420×560
to `build/panel-previews/` (active, scrolled back, waiting, missing language,
stop confirmation, search in light/dark and the dark panel, Italian copy) for
comparison with the design board. It writes the Call shell and the call detail's Riassunto, Trascrizione, Attività
and summary-regeneration states at 1080×720 to `build/history-previews/` (light,
Italian fixtures, regeneration exercised against the real worker with no
provider connected). The same suite drives the header's diagnostics menu on
every tab, the local re-transcription sheet and the queued, running and failed
Trascrizione rows against a temporary archive: `call-detail-more-menu.png`,
`call-detail-retranscription.png`, `call-detail-activity-queued.png`,
`call-detail-activity-failed.png` and `call-detail-diagnostics-copied.png`. The Trascrizione previews include Originale, Entrambi and
Italiano on a call translated mid-way, a microphone turn that keeps its
original, a call without live translation, the audio player while playing and
the list scrolled away from the playing turn. `call-detail-rename.png` shows the
in-place title editor and `call-detail-delete.png` the delete confirmation over
the dimmed window; the suite deletes its own fixture call through the real Trash
and removes it afterwards. `call-detail-transcript-cloud.png` shows
**Ritrascrivi nel cloud** with cloud transcription configured,
`call-detail-cloud-confirmation.png` the confirmation that names the audio,
the provider and the model, and `call-detail-transcript-cloud-result.png` the
result on the same call. The upload never runs in tests: the confirmation is
opened and cancelled, and a finished run is represented by the worker's real
output files and artifact rows. The suite runs with
`ASCOLTO_SILENT_AUDIO=1`: the player keeps its real timeline on the wall clock
but never opens an audio device, so the tests make no sound.
`make dmg` writes `dist/Ascolto-<version>.dmg` with the signed app and an
`Applications` shortcut. The first release build downloads the Apple Silicon
CPython distribution and dependency wheels pinned in `scripts/dmg-runtime.sha256`.
It verifies each download and caches it in `build/dmg-runtime`. Set
`ASCOLTO_DMG_CACHE` to reuse a populated cache offline. The DMG build installs
the wheels in its staging copy, checks the interpreter, native dependencies
and TLS certificates, and signs the app and image with `CODESIGN_IDENTITY`
(ad hoc by default). `make bundle` continues to use the local development
environment. When updating the worker requirements, update the pinned wheels
and their upstream SHA-256 digests in the same change.

See [LOCAL_STT.md](LOCAL_STT.md) for opt-in native runtime and production-pipeline
verification with preinstalled weights and synthetic speech.

## Activity diagnostics checks

The macOS bundle includes the approved listening-ear application icon. Rebuild
its standard and Retina representations with `sh scripts/build_app_icon.sh`
after updating `assets/ascolto-app-icon.png` (1024px, transparent corners).
The editable vector source is `docs/design/ascolto-app-icon.svg` and the
corresponding FigCraft identity board. Packaging adds `CFBundleIconFile` and
copies the ICNS resource before signing.
`make test-app-icon` renders the production icon loader against the bundle and
checks the approved green artwork, transparent corners and native-sized inset;
this rejects both a generic application placeholder and an oversized raw tile.

`make test-diagnostics` runs the metadata snapshot, guarded retry and cooperative
cancellation fixture tests without provider calls. `make test-activity` renders
and verifies the native AppKit window in light/dark appearance. GTK diagnostics
are covered by `make test-tray` under Xvfb, including filtering and the copy
preview; an SVG loader is required by the existing icon tests. See
[Activity and diagnostics](design/activity-diagnostics.md).

`make test-nemotron-ssd` runs synthetic bounded-cache, fused/separate BF16 and Q8_0 graphs,
reference F32 convolution, native repacker, corpus scorer and native capture-queue
replay tests. Metal, wide-slot and mapping fallback variants are documented in [LOCAL_STT.md](LOCAL_STT.md). The ordinary
model-manager suite includes native preparation, verified descriptors,
cancellation during preparation/verification, corrupt output, directory
replacement, missing preparation ABI and restart cleanup. No speech weights are
required for these suites. Full-model tests use separately installed packages in
a temporary config and never use the microphone or cloud.

Prepare the optional public English evaluation corpus with
`python3 scripts/prepare_nemotron_eval.py`. This downloads the checksum-verified
LibriSpeech test archives into ignored `build/nemotron-eval/`; it selects 20
speakers before inference and creates long, seeded noisy and overlap probes.
Score decoder JSONL with
`python3 scripts/score_nemotron_eval.py --manifest build/nemotron-eval/manifest.tsv --results RUN.jsonl --output REPORT.json`;
add `--baseline BASELINE.jsonl` for transcript and accuracy/performance deltas.
Overlap probes are excluded from WER/CER. This small read speech subset does not
establish conversational-call accuracy.

Replay measured decoder delays through the unchanged portable C capture queue
with `python3 scripts/replay_nemotron_queue.py --manifest build/nemotron-eval/manifest.tsv --results RUN.jsonl --duration-seconds 1800 --output build/nemotron-eval/queue.json`.
The accelerated replay verifies indexed PCM order, equal-duration overflow
silence on both channels and final drain. It does not exercise microphones, VAD,
or live recognition. Run just the lightweight scoring/replay fixtures with
`python3 -m unittest discover -s tests -p 'test_nemotron_eval.py'` and
`python3 -m unittest discover -s tests -p 'test_nemotron_queue_replay.py'`.

## Live transcript measurement

`bin/ascolto-live-replay` replays a dual-channel call through the unchanged live
runtime on the wall clock. Build it with
`make -f Makefile.macos bin/ascolto-live-replay` (it is not part of `all`, because
it drives the real speech model):

`./bin/ascolto-live-replay --mic tests/fixtures/call_mic.wav --sys tests/fixtures/call_sys.wav --out DIR [--speed 1.0] [--language it] [--keywords "a,b"] [--refine turbo] [--models-config PATH] [--translate]`

Both WAVs must be 16 kHz mono; the harness fails with a clear message otherwise.
It writes a private config and database in `DIR`, starts the runtime, feeds 20 ms
blocks with the system reference before the microphone, and pads a shorter
channel with silence. It then stops the runtime and prints audio seconds, wall seconds, the number of
`live_translation` events, the JSONL path and caption delays. `--speed 1` is real
time, `--speed 2` twice as fast, and `--speed 0` as fast as the process can feed;
the live worker bounds its queue to two seconds, so an unthrottled replay drops
turn audio and produces fewer captions. A caption delay is the wall time at which
the turn first appears in `ascolto_live_app_copy_live_state` (polled every 100 ms)
minus the turn's end on the audio timeline, so a delayed caption adds its latency
to mean/p50/p95/max and an accelerated replay reports negative delays.

`--refine turbo` runs the production Whisper large-v3-turbo refiner. It reads the
installed model through `~/.config/ascolto/config.json` (or `--models-config
PATH`) without downloading, selecting or removing anything, and fails clearly if
`whisper-turbo-q5` is not ready. Such a run also prints refined event counts by
status, per-window refinement latency (mean/p50/p95/max of the callback wall
time) and the maximum draft backlog in seconds. `--translate` turns live
translation on for the replay, so refined turns exercise the translation path.
Without `--refine turbo` the replay stays draft-only as before.

Score the resulting JSONL against hand-corrected text with
`python3 scripts/score_live_transcript.py --jsonl DIR/Live-translation/live-translation.jsonl --reference REF.txt [--reference REF2.txt] [--json]`.
A reference is UTF-8 text with optional leading headers `# channel: SYS|MIC`
(default SYS), `# start_s: <float>` and `# end_s: <float>` (default whole call);
the rest is the corrected text. A caption belongs to that reference when its
channel matches and its midpoint falls inside the range. The `draft` hypothesis
concatenates the `live_translation` source texts in time order; each `refined`
hypothesis uses the latest `refined` event from that model that lists a turn (`{"event":"refined",
"turns":[{"turn":n,"text":"…"}],"model":"…"}`) and the draft for the turns it
does not list, with one row per model. Text uses the Nemotron normalization plus
Italian words for digit tokens 0-100 (`28` and `ventotto` are the same token), so
numbers do not count as recognition errors. The table reports reference words,
WER with substitutions/deletions/insertions, and micro-averaged totals per
channel. Every model uses the same reference word count as the draft. A window
with no captions counts as deletions for every model. The scorer
is stdlib-only and its fixtures run with
`python3 -m unittest tests.test_score_live_transcript`.

## Native post-call queue

`make test-echo` builds the pinned native SpeexDSP dependency and checks speaker
bleed cancellation, quiet double talk, headphone passthrough, deterministic replay
and exact partial-tail drainage. macOS links it statically; capture and archives
stay original. `make test-deferred` additionally verifies processed MIC/original
SYS at the model boundary, checkpoint resume and legacy version-2 compatibility.

`make test-deferred` verifies the durable native store, worker and production
capture/replay pipeline using synthetic PCM and model stubs. It covers checkpoint
resume without duplicate inference or utterances, cancellation, model reuse,
recording priority, corrupted/replaced sources, crash recovery and cleanup after
durable completion. No microphone, model download or cloud service is used.
See [post-call transcription](design/post-call-transcription.md) for lifecycle,
retention and recovery contracts. The shipped macOS app enables this mode;
existing live harnesses remain available for explicit algorithm comparisons.

`make test-retranscribe` verifies historical-call preparation with synthetic
16/48 kHz WAV and native M4A AAC, separate version artifacts, unchanged source
hashes, frozen model/language/vocabulary, duplicate protection, cancellation and
transaction rollback. macOS codec services must be available outside a restricted
sandbox. `make test-activity` renders the single-call list in light/dark appearance and
checks the Advanced list's retry routing (a failed transcription hands off to
the call's own choice, a failed summary uses the recap request) and cancellation.
