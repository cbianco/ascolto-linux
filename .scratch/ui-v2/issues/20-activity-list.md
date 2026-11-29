# 20: Activity and diagnostics page as designed

Status: ready-for-agent
Blocked by: 12
Spec: ../spec.md

## What to build

Replace the embedded two-pane Activity view under Advanced > Activity & diagnostics with the page of board 08b: one compact list of calls, each with its latest operation (summary, transcription, translation) and time, its status, and "Riprova" when that operation failed and can be retried; below it "Copia diagnostica" and the note that diagnostics contain no audio or call text. Italian and English copy.

Approved by the user on 2026-11-29, accepting that the "Technical details" and "Attempts" tabs leave the interface; their information must be in the copied diagnostics.

Recovery actions must keep a home: cancelling a running job, and the local transcription queue panel (state, cancel, resume), stay reachable on this page. Retries keep the same guards as today (provider/model configured, saved audio present, consent). Every entry point that opened the old view (menu shortcuts, `performAITask:`) lands here and still shows failures and result locations.

## Acceptance criteria

- [ ] Page matches board 08b for completed, failed and running rows
- [ ] Failed work can be retried and running work cancelled from the list
- [ ] Copied diagnostics cover all calls, include attempts and technical details, and contain no audio or call text
- [ ] Old two-pane view removed on macOS, with its now unused code; Linux untouched

## Comments
