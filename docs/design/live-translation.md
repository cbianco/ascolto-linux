# Live translation

Status: implemented on macOS through Apple Translation, wired into capture, the
menu and the floating panel. The Bergamot fallback is not implemented; a Mac
without the translation toolchain keeps the original live text and says so.

## Product decisions

- One-way translation for the Ascolto user: system audio (other participants)
  is translated into Italian. The microphone is not translated.
- macOS only for the first version. The portable core and Linux paths remain
  unchanged.
- A completed VAD turn is shown as original text followed by its translation.
  Partial hypotheses are not displayed.
- The live output is provisional. Post-call transcription remains the canonical
  transcript and keeps full diarization.
- Live translation is enabled per call, default off. The menu action and the
  global shortcut `Option-Command-L` toggle it; a small `IT` badge shows that it
  is active.
- The floating panel is non-activating, resizable, scrollable for the whole call,
  follows system light/dark appearance, and never takes keyboard focus on its
  own. It is hidden from screen sharing where macOS permits and stays open after
  stop. Scrolling back stops auto-follow and offers `Torna al live`.
- The magnifier opens a search row under the header. Search covers the live
  translation and the original, highlights every occurrence and shows the
  current match as `1 di 2` with previous/next arrows. Opening search is the
  one deliberate keyboard hand-off: the field takes focus, auto-follow pauses
  while it is open, and Escape or closing search/panel returns focus to the call
  app. Capture and translation continue unchanged.
- Live speaker labels are provisional and are corrected once at stop by a final
  pass over the stored turn embeddings. They are independent of post-call
  speaker numbering.
- The live artifact is created when the feature is enabled, even before the
  first turn: `<call>/Live-translation/live-translation.jsonl` and
  `live-translation.md`. One file per call. Pause/resume events document gaps.
- `start_s`/`end_s` count from the start of the live runtime, not of the
  recording. Every `live_translation_start` event therefore carries
  `start_offset_s`, the runtime's offset on the recording timeline, and the
  reader applies it to the segments that follow. Turning translation on
  mid-call, or off and on again, appends another start event to the same file;
  events written before the field existed read as offset 0.
- The call detail's **Trascrizione** tab reads the same artifact: for a
  translated call it offers Originale, Entrambi and Italiano, and a translated
  segment joins the canonical turn of the Others it overlaps most. A segment
  over no such turn is not shown, while the artifact keeps it.
- The artifact contains the original text, translation, detected language,
  engine, per-turn speaker label and translation status. A `translation_pending`
  or `translation_unavailable` status is explicit; empty text is never invented.
- Live failures are isolated: capture, archives and post-call transcription
  continue. One retry is allowed; a persistent failure disables only the live
  panel and records a visible status.
- No live audio or text is sent to a cloud service.

## Translation engines

The engine is selected by the running macOS version.

| macOS | Engine | Model | Notes |
| --- | --- | --- | --- |
| 26+ | Apple Translation through a bundled Swift helper | Managed by macOS | Text only; language packs must be installed |
| earlier | Bergamot (Marian) C++ library | en-it `base-memory`, about 31.6 MB | Downloaded from Mozilla, SHA-256 verified |

On macOS 26+, the Settings section shows installed and supported languages. A
supported but uninstalled language shows `Open System Settings`; the app does
not try to download Apple language packs programmatically. On older macOS, the
app owns the Bergamot model download, verification and removal.

The app targets Italian as the target language. Multiple source languages may be
enabled; auto-detection selects the model per turn. A manual source-language
override is available. Turns already in Italian are shown without translation.
If a detected language has no installed model, the original remains and the
panel shows a crossed translation icon that opens Settings plus the subtitle
`Solo originale`; nothing is downloaded during a call.

## Pipeline

```text
SYS PCM -> capture consumer -> canonical PCM files and post-call job
                 |
                 +-> bounded live queue -> live worker
                                             |-> streaming VAD turn
                                             |-> Whistle ASR + embedding
                                             |-> diarizer (provisional label)
                                             +-> sentence splitter -> translation backend
                                                                         |-> panel snapshot
                                                                         +-> live artifact
```

- The live worker never holds the session/ASR mutex during inference. UI and
  stop do not wait on it.
- The live queue is best effort. If the worker falls behind, live-only audio is
  skipped and a gap is recorded; canonical PCM and post-call processing are
  unaffected.
- ASR is serialized with deferred post-call inference. The bundled Whistle model
  is already resident; live translation does not load a second ASR model.
- A translation worker is separate from ASR so the original turn can appear
  immediately while translation is in flight.
- Translation is sentence-based. Turns without punctuation are translated as one
  bounded block; boundaries are never fabricated.
- The translation helper is a long-lived child process. Requests and responses
  are one JSON object per line over stdin/stdout. The C transport enforces a
  15-second timeout, kills and restarts the helper after a timeout or crash.
- The panel reads copied snapshots only. The artifact is written with mode 0600
  and replaced atomically when final speaker labels are corrected at stop.
- Post-call transcription, archives and the existing transcript schema are not
  changed.

## Helper protocol

Request:

```json
{"id":1,"text":"Can everyone hear me okay?","source":"en","target":"it"}
{"id":2,"op":"status","source":"en","target":"it"}
```

Response:

```json
{"id":1,"ok":true,"text":"Tutti possono sentirmi, va bene?"}
{"id":2,"ok":true,"status":"installed"}
{"id":1,"ok":false,"error":"not_installed"}
```

Stable error codes: `not_installed`, `unsupported_pair`, `same_language`,
`cancelled`, `translation_failed`. The helper keeps one `TranslationSession`
per language pair and emits no diagnostic text on stdout.

## Quality gate

The gate was evaluated on 50 synthetic English meeting phrases. The judgement
is human and does not establish real-call accuracy.

| Engine | p50 | p95 | Strictly usable |
| --- | --- | --- | --- |
| Bergamot en-it | 11 ms | 14 ms | about 70-74% |
| CTranslate2 + OPUS-MT | 34 ms | 45 ms | about 70% |
| Qwen2.5-1.5B, llama.cpp | 214 ms | 1.9 s | worse; hallucinations |
| Apple Translation | 0.7 s | 1.6 s | best; about 90% understandable |

Apple Translation is the only tested on-device option close to the product
target. The Bergamot fallback is documented as lower quality; the 90% target
applies to macOS 26+ only. If a real-call review shows insufficient quality,
the next candidates are a larger local model or an explicitly approved cloud
translation route; neither is part of this change.

## Verification

- `make test-translation` builds the Swift helper and exercises status,
  translation, JSON quoting and same-language rejection. It requires macOS 26
  and installed English/Italian language packs; it skips when unavailable.
- The helper is copied to `Ascolto.app/Contents/Resources/ascolto-translate` and
  signed with the app.
- Existing post-call, regression, settings, control and menu smoke tests must
  remain green. They do not exercise the live pipeline yet.

## Remaining work

1. Streaming VAD and the bounded live worker, with a stop/drain path and
   overflow accounting.
2. Panel, menu toggle, shortcut, badge and Settings section.
3. JSONL/Markdown writer, pause/resume events and final speaker-label rewrite.
4. Bergamot fallback, model manifest/download and its quality tests.
5. Real-call review and latency measurements on the development Mac.
