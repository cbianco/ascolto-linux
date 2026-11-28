# 01: Stable signing and correct permission status

Status: ready-for-human
Blocked by: None (can start immediately)
Spec: ../spec.md

## What to build

The app reports system audio and accessibility as granted when they are. Grants survive rebuilds because the bundle is signed with a stable identity. Likely cause: ad-hoc signing ties grants to one binary hash. Needs the user to choose the certificate and re-grant permissions once.

## Acceptance criteria

- [ ] Bundle signed with the chosen identity; designated requirement no longer tied to the binary hash
- [ ] After re-granting and rebuilding, both permissions still read as granted
- [ ] Checked whether the system-audio status also needs to recognise the audio-only grant, and fixed if so

## Comments
