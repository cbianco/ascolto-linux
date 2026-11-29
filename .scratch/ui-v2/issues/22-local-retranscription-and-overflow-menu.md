# 22: Local re-transcription and overflow menu in the call detail

Status: ready-for-agent
Blocked by: 07, 20
Spec: ../spec.md

## What to build

Approved by the user on 2026-11-29 on the v2 page ("02 Dettaglio call · attività", "… ritrascrivi", "… scelta ritrascrizione", "… trascrizione fallita", "… in coda", "… menu altro").

- Header of every call detail tab: a "more" button (three vertical dots) immediately left of the folder button, with tooltip and accessibility label. Its menu holds "Copia diagnostica" with the caption "Senza audio né testo della call". After copying, a short "Diagnostica copiata" confirmation appears near the button and goes away by itself. The Activity tab loses its "Copia diagnostica" button and the footnote.
- Activity tab, "Trascrizione" row: "Ritrascrivi sul Mac" (no ellipsis) when the call has kept audio. It opens the choice of model, precision (row shown only for Nemotron) and language, with "Gestisci modelli", "Annulla", "Ritrascrivi". Behaviour and guards are those of the former "Transcribe again" of the Activity view: the new transcription is queued, the previous transcript and original audio are preserved, the model for future calls does not change.
- States on that row: "Non riuscita" with the reason and "Riprova" (no ellipsis), which opens the same choice; "In coda" / "In corso" with model name and no button.

This also finishes ticket 20, whose implementation is already in this worktree and was not accepted as is:

- "Riprova" on the Advanced list for a failed transcription must open this call's choice, never run the summary retry. Check which request `retry_request` really carries.
- No archive or database reads on the main thread (call titles are currently looked up there on every refresh).
- All copy goes through `strings.m` (Italian and English), including worker status messages.
- Remove the unused code left by the rewrite (local model plumbing that now does nothing, needless public properties in the header).
- Restore equivalent test coverage for the local re-transcription that the rewrite deleted.

## Acceptance criteria

- [ ] Re-transcribing a kept call queues a new version and preserves the previous one; verified through the app
- [ ] Row states match the boards
- [ ] Diagnostics copy from the menu on every tab, with confirmation, no audio or call text
- [ ] Ticket 20 criteria still hold and the review points above are fixed

## Comments
