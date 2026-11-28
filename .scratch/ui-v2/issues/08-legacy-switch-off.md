# 08: Switch the legacy cloud flow off on upgrade

Status: ready-for-agent
Blocked by: None (can start immediately)
Spec: ../spec.md

## What to build

Starting the app with an old configuration turns off legacy cloud recap and spoken recap, so nothing keeps uploading once their switches are gone.

## Acceptance criteria

- [ ] Old configuration loads with both preferences off and persisted
- [ ] Other preferences unchanged
- [ ] User is not left with a legacy upload path

## Comments
