# Spec: Ascolto macOS UI v2

Status: ready-for-agent

Design reference: FigCraft page "Ascolto / v2 (macOS)" and the behavior note beside it in the design documentation.

## Problem Statement

The macOS window is hard to use. Home repeats the same setup problem several times, settings are grouped by technology rather than by what the user wants to do, rare and legacy tools sit next to everyday ones, and the same setting appears in several places. Finding a call, reading it, replaying it or fixing it (title, speaker names, deletion) is awkward or impossible. Some permission states are reported wrongly.

## Solution

Two destinations: **Call** and **Settings**. The window opens on a searchable list of calls. A call's detail holds everything about that call: summary, **Canonical transcript** with audio playback and translation, activity, and its actions. Settings only configure, in short pages. The live panel, menu bar and onboarding follow the same rules. The legacy cloud flow loses its UI and is switched off.

## User Stories

1. As a user, I want the window to open on my calls, so that I reach what I came for immediately.
2. As a user, I want only Call and Settings in the sidebar, so that I know where everything is.
3. As a user, I want a large search field, so that I can find a call by title, date or something that was said.
4. As a user, I want calls grouped by day with the title most prominent, so that I recognise the right one at a glance.
5. As a user, I want one row per call even after retranscribing it, so that the list is not duplicated.
6. As a user, I want calls with audio only to stand out, so that I notice what needs attention.
7. As a user with a missing required permission, I want a banner and a badge that lead to Settings, so that I can finish setup.
8. As a user, I want the call being recorded to be the first card in the list, so that I can see it is running.
9. As a user, I want to pause or stop from that card, so that I need no other window.
10. As a user, I want stop to ask for a second click, so that I do not end a recording by mistake.
11. As a user, I want a call's header to show date, time, duration, participants and language, so that I know which call it is.
12. As a user, I want to rename a call in place, so that titles are meaningful.
13. As a user, I want to delete a call after confirming, with its files moved to the Trash, so that mistakes are recoverable.
14. As a user, I want no delete on the call being recorded, so that I cannot destroy it mid-call.
15. As a user, I want to show a call's files in Finder, so that I can use them elsewhere.
16. As a user, I want Summary, Transcript and Activity tabs, so that each answers one question.
17. As a user, I want a details column with participants, model and existing files, so that facts are out of the reading flow.
18. As a user, I want to regenerate a summary from the Summary tab and see it running, so that I know it is working.
19. As a user, I want each speaker to keep one colour in turns, audio timeline and details, so that I can follow who spoke.
20. As a user, I want to click a speaker name and rename it for the whole call, so that "Speaker 1" becomes a person.
21. As a user, I want calendar attendees suggested when renaming, so that I type less.
22. As a user, I want giving two speakers the same name to merge them, so that over-splitting is fixable.
23. As a user, I want to play the call's audio with play, pause, ten second skips and speed, so that I can check what was said.
24. As a user, I want the transcript to follow playback and highlight the current turn, so that I do not lose my place.
25. As a user, I want to click a turn to jump the audio there, so that I can verify a sentence.
26. As a user who scrolls away, I want a way back to the playing turn, so that following resumes when I choose.
27. As a user of a call without kept audio, I want a quiet note instead of disabled controls, so that I understand without alarm.
28. As a user of a translated call, I want to read the original, the Italian or both, so that I choose how I read.
29. As a user, I want to retranscribe a specific call in the cloud, with a confirmation naming what leaves the Mac, to whom and with which model, so that I stay in control of my audio.
30. As a user, I want to see what happened to a call and copy diagnostics without audio or text, so that I can report a problem safely.
31. As a user, I want a Permissions page showing necessary and optional permissions with a readable status, so that I know what is missing.
32. As a user who already granted a permission, I want it reported as granted, so that I do not chase a false problem.
33. As a user, I want General to hold language, call folder, automatic monitoring and the introduction, so that basics are in one place.
34. As a user, I want Transcription to hold model, languages, speaker recognition, devices and audio retention, so that capture choices are together.
35. As a user, I want to pick, download, cancel and remove local models in one sheet, so that I manage them in one place.
36. As a user, I want Live translation settings and live panel options together, so that I can tune the feature.
37. As a user, I want to connect an AI summary provider and see connected or not connected on one page, so that setup is simple.
38. As a user, I want disconnecting to ask first, so that I do not lose my key by accident.
39. As a user, I want keywords, cloud transcription and diagnostics under Advanced with breadcrumbs, so that rare things stay out of the way.
40. As a user, I want automatic cloud transcription offered only after a model is chosen and upload allowed, so that I never think it is active when it is not.
41. As a user of the legacy cloud flow, I want it turned off on upgrade, so that nothing keeps sending audio with no switch to stop it.
42. As a user in a call, I want the live panel to show the translation large and the original small, so that I follow at a glance.
43. As a user, I want pause and stop away from close in the panel, with stop confirmed, so that closing never ends a recording.
44. As a user without the language pack, I want a small icon that opens Settings and the original still shown, so that the panel stays usable.
45. As a user who scrolls back, I want a way to return to live, so that I do not miss new turns.
46. As a user, I want to search the **Live transcript** and its translation in the panel, so that I can recover something said earlier.
47. As a user, I want the panel to take keyboard focus only when I open search and give it back on Escape, so that my call app keeps working.
48. As a user, I want a short menu with state, recording controls, live translation, the panel, the window, settings and quit, so that the menu is fast.
49. As a user, I want a missing required permission highlighted in the menu, so that I can fix it from there.
50. As a user, I want quitting while recording to ask first, with Cancel as default, so that Command-Q does not cut a call.
51. As a new user, I want three onboarding steps (welcome and privacy, permissions, live translation), so that I start quickly.
52. As a keyboard or VoiceOver user, I want every icon-only control labelled and statuses readable without colour, so that I can use the app.

## Implementation Decisions

- macOS only; Linux keeps its UI and both builds keep working.
- No Home. Sidebar identical everywhere; settings pages are indented under Settings; breadcrumbs only below Advanced.
- Italian copy says "riassunto", never "recap"; artifact file names do not change. "Others" is shown as "Altri".
- Settings configure; actions on a call live in its detail. Unavailable actions are removed and explained quietly, not greyed out with a warning.
- Destructive and data-leaving actions confirm.
- Window and panel work from copied snapshots; archive reads, writes and cloud calls run in the background.
- New archive write paths (rename call, delete call, rename or merge speakers) go through the storage layer. Speaker labels are unique per session and channel, so a merge reassigns utterances before removing the speaker.
- Delete moves files to the Trash and removes the call, including its retranscription versions.
- A call and its local retranscription versions (marked by the source session in session metadata) are presented as one call.
- Playback seeks and follows using utterance start and end times. Audio retention stays on by default because playback depends on it.
- Cloud retranscription must accept a chosen call; today cloud actions work on the latest session.
- Upgrade turns the legacy cloud recap and spoken recap preferences off. Spoken recap is not carried over. Removing legacy code comes later.
- Shortcuts are menu key equivalents, never global. Live translation moves from Option-Command-L to Command-L; Option-Command-L opens the live panel.
- Screen sharing exclusion is described as best effort.
- The application bundle is signed with a stable identity so that permission grants survive rebuilds.

## Testing Decisions

- One seam, agreed with the user: the real app on a temporary archive, driven through the menu, the main window and the live panel, as the existing history test already does.
- Assert only what a user can observe or what persists: visible text and controls, menu items, database rows, files on disk or in the Trash, configuration values.
- Two substitutes only: the player's audio output and permission states. No network.
- The live panel is exposed to the same seam rather than given its own.
- Prior art: history, activity and settings AppKit tests; storage, database and retranscription tests.
- Settings previews must compose sidebar and page, since AppKit does not cache the off-screen content view.

## Out of Scope

- Linux UI.
- Dark appearance of the main window (not designed).
- English copy for the new screens (not written).
- OpenAI sign-in and OpenCode plan variants of AI summaries, experimental models subpage, empty, loading and error states, windows smaller than 1080x720 (not designed).
- Removing legacy cloud code.
- Open at login, space used figure, global hotkeys.

## Further Notes

- Open question: the detail shows the **Canonical transcript**, but **Live translation** renders the **Live transcript**, which covers only the Others and is segmented differently. How translations attach to canonical turns is undecided (ticket 06).
- The design file has several times reverted to an older state while open; check the open document against disk before saving it.
