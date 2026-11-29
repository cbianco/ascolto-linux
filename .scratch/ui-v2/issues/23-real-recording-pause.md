# 23: Pause must really pause the recording

Status: done
Blocked by: None (can start immediately)
Spec: ../spec.md

## Problem

"Pausa" in the menu, the live panel and the recording card calls `ascolto_live_app_set_paused`, which is the old "pause monitoring" preference:

- manual recording: the state stays RECORDING, so audio keeps being captured, transcribed and translated while the interface says "In pausa";
- automatic recording: the session is stopped, with no confirmation.

Found in review on 2026-11-29.

## Behaviour (approved by the user on 2026-11-29)

"Pausa" pauses the current recording, manual or automatic. The session stays open. Incoming audio is discarded and replaced by equal-duration silence on both channels, so files, transcript times, player and translation offsets keep one timeline; nothing from the paused interval is transcribed or translated. Resume continues the same call. Stop works while paused. The automatic end of a call still closes the session. The pause is a state of the session: it is not persisted and a new session starts unpaused.

Automatic start of recordings stays, as the user asked: the "Monitoraggio automatico" switch in Settings > General is unchanged. The old persisted "monitoring suspended" preference has no control left in the macOS v2 interface, so on macOS a stored value must no longer keep automatic start off. The Linux build keeps its current behaviour.

## Acceptance criteria

- [ ] No captured sample from a paused interval reaches files, transcription or translation
- [ ] Pausing never ends a recording
- [ ] Menu, live panel and card agree on the paused state; Linux still builds and behaves coherently

## Comments

Known limit from review: silencing happens when the consumer takes the audio, so on Resume any samples still queued from the pause (milliseconds with post-call transcription) are processed as recorded.
