# 15: Retranscribe a chosen call in the cloud

Status: done
Blocked by: 05, 12
Spec: ../spec.md

## What to build

From a call's Transcript tab, confirm what is sent, to whom and with which model, then retranscribe that call.

## Acceptance criteria

- [x] Offered only when cloud transcription is enabled and audio exists
- [x] Nothing is sent before confirmation
- [x] Result shows on the same call, not as a duplicate

## Comments

- Review fix: "cloud transcription is enabled" means a model is chosen and
  upload is allowed. The automatic switch only covers uploading after every call;
  the worker requires consent, not that switch, for one chosen call.
- The confirmation uses the board's copy (what is sent with the call duration,
  the provider, the model; **Annulla** / **Invii e trascrivi**). Confirming runs
  `ai_providers.py` with `{"action":"transcription","session_id":…}` in the
  background, so the worker registers `cloud_md`/`cloud_jsonl` on that same
  session under `Data/Transcription-history/`; no version session and no second
  card are created and the local transcript is not replaced.
- No board exists for the finished state: the cloud turns are read from the
  worker's JSONL and shown under the canonical turns as "Trascrizione cloud ·
  <model>".
- `make test-history` never accepts the confirmation (no network, no
  credentials): it asserts the sheet's content and that nothing was written,
  cancels, and then represents a finished run with the worker's real output
  files and artifact rows.
