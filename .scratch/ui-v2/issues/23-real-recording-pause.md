# 23: Pause must really pause the recording

Status: needs-info
Blocked by: None (can start immediately)
Spec: ../spec.md

## Problem

"Pausa" in the menu, the live panel and the recording card calls `ascolto_live_app_set_paused`, which is the old "pause monitoring" preference:

- manual recording: the state stays RECORDING, so audio keeps being captured, transcribed and translated while the interface says "In pausa";
- automatic recording: the session is stopped, with no confirmation.

Found in review on 2026-11-29.

## Proposed behaviour (waiting for approval)

While paused the session stays open for both kinds of recording. Incoming audio is discarded and replaced by equal-duration silence on both channels, so the timeline holds; nothing is transcribed or translated. Resume continues the same call. Automatic call end still closes it.

## Acceptance criteria

- [ ] No captured sample from a paused interval reaches files, transcription or translation
- [ ] Pausing never ends a recording
- [ ] Menu, live panel and card agree on the paused state; Linux still builds and behaves coherently

## Comments
