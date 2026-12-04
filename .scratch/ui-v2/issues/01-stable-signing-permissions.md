# 01: Stable signing and correct permission status

Status: ready-for-human
Blocked by: None (can start immediately)
Spec: ../spec.md

## What to build

The app reports system audio and accessibility as granted when they are. Grants survive rebuilds because the bundle is signed with a stable identity. Likely cause: ad-hoc signing ties grants to one binary hash. Needs the user to choose the certificate and re-grant permissions once.

## Acceptance criteria

- [x] Bundle signed with the chosen identity; designated requirement no longer tied to the binary hash
- [ ] After re-granting and rebuilding, both permissions still read as granted
- [x] Checked whether the system-audio status also needs to recognise the audio-only grant, and fixed if so

## Comments

2026-11-29: identity chosen by the user, stored in the untracked `Makefile.local`. The audio-only grant was not recognised and now is. Left for the user: quit and relaunch, re-grant once, rebuild, confirm both permissions still read as granted. The chosen certificate expires 2027-01-03.

2026-11-29, later: the chosen certificate (659W28U98Z) turned out to be revoked and macOS trashed the app as malware. The user chose to drop certificate signing; `Makefile.local` removed, builds are ad-hoc again, so grants break on rebuild. The audio-only grant fix stays.

2026-11-29, installed: signed with the user's other personal certificate (7U84DBATQ4, checked not revoked or expired, valid to 2027-02-12), chosen by SHA-1 in `Makefile.local`. Saved permissions were bound to earlier builds and were reset with `tccutil` for this bundle id. Left: re-grant once, rebuild, confirm they hold.
