# Live translation

Status: implemented on macOS through Apple Translation, wired into capture, the
menu and the floating panel. The Bergamot fallback is not implemented; a Mac
without the translation toolchain keeps the original live text and says so.

## Product decisions

- On macOS, the live transcript includes microphone and system-audio turns.
  The panel shows each completed turn with its source text and channel. Italian
  translation is optional and defaults to off. Post-call transcription produces
  the canonical transcript and speaker identification.
- With the Ascolto status menu open, **Command-L** toggles **Translate into
  Italian** and **Option-Command-L** opens **Live transcript**. Closing the
  panel leaves recording and translation running.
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
- The recording creates `<call>/Live-translation/live-translation.jsonl` and
  `live-translation.md` before the first turn. Turning translation off keeps
  both caption workers and the files open. Each turn retains its channel, source
  language and source text. The translation status is `not_requested` while
  translation is off, `ok` on success and `unavailable` on failure.
  Speaker relabeling and explicit pause/resume events remain deferred.
- Each `live_translation_start` gives the runtime's offset on the recording
  timeline. The reader adds that offset to each turn's `start_s` and `end_s`.
  Older start events without the offset use zero.
- The call detail's **Transcript** tab offers original, bilingual and Italian
  views for translated calls. Each translation joins the canonical turn on its
  channel with the greatest time overlap. An event without a channel uses SYS
  for compatibility with the earlier system-only format. Unmatched segments
  remain in the artifact.
- A translation error leaves the original text readable. The live path reports
  artifact errors independently so canonical recording can continue.
- No live audio or text is sent to a cloud service.

## Translation engines

The engine is selected by the running macOS version.

| macOS | Engine | Model | Notes |
| --- | --- | --- | --- |
| 26+ | Apple Translation through a bundled Swift helper | Managed by macOS | Text only; language packs must be installed |
| earlier | Original live captions | Whistle | Bergamot translation remains deferred |

On macOS 26+, the Settings section shows installed and supported languages. A
supported but uninstalled language shows `Open System Settings`; the app does
not try to download Apple language packs programmatically. Earlier macOS versions retain original live text.

The app targets Italian as the target language. Multiple source languages may be
enabled; auto-detection selects the model per turn. A manual source-language
override is available. Turns already in Italian are shown without translation.
If a detected language has no installed model, the original remains and the
panel shows a crossed translation icon that opens Settings plus the subtitle
`Solo originale`; nothing is downloaded during a call.

## Pipeline

```text
MIC/SYS PCM -> capture consumer -> canonical PCM files and post-call job
                         |
                         +-> bounded queue per channel -> VAD -> shared Whistle ASR
                                                            |
                                                            +-> optional translation
                                                            +-> panel and live artifacts
```

- Live inference runs off the capture consumer. The live and deferred
  transcription paths serialize access to the shared Whistle engine.
- Each live queue can drop input under pressure. The worker preserves the
  recording timeline across that gap and canonical capture keeps running.
- Translation is sentence-based. Turns without punctuation are translated as one
  bounded block; boundaries are never fabricated.
- The translation helper is a long-lived child process. Requests and responses
  are one JSON object per line over stdin/stdout. The C transport enforces a
  15-second timeout, kills and restarts the helper after a timeout or crash.
- The panel reads copied snapshots. Live artifact files have mode 0600.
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
- `make test-live-translation` exercises the portable caption pipeline. The
  native regression and History suites cover capture and the transcript UI.

## Remaining work

1. Explicit pause/resume events and final speaker relabeling.
2. Bergamot fallback, model manifest/download and quality tests.
3. Real-call review and latency measurements on the development Mac.
