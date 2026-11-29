# 06: Translation inside the Transcript tab

Status: ready-for-agent
Blocked by: 05
Spec: ../spec.md

## What to build

For translated calls a selector shows Originale, Entrambi or Italiano. Live translation renders the Live transcript (Others only, own segmentation), not the canonical turns.

Pairing rule (approved 2026-11-29): attach each translated segment to the canonical turn of the Others that it overlaps most in time. A segment overlapping no such turn is not shown; the artifact keeps it.

Timing, verified in code: `start_s`/`end_s` in `Live-translation/live-translation.jsonl` count from the start of the Live translation runtime, not of the recording. They coincide only when translation was on from the start; turning it on mid-call (or off and on again) shifts them, and the same file is appended to. So new `live_translation_start` events must carry the runtime's offset on the recording timeline, applied to the segments that follow. Note that the runtime also starts before the chunkers are reset at session start, where the offset is 0. Events without the field are read with offset 0.

## Acceptance criteria

- [x] Pairing rule decided
- [ ] Segments pair correctly when translation was turned on mid-call
- [ ] Selector appears only for translated calls
- [ ] Single-language views use compact turns

## Comments
