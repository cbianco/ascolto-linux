# 07: Rename and delete a call

Status: done
Blocked by: 04
Spec: ../spec.md

## What to build

Rename edits the title in place. Delete confirms, moves the call's files to the Trash and removes it from the list.

## Acceptance criteria

- [ ] Return saves, Escape cancels, empty title restores
- [ ] Delete removes the call and its retranscription versions; files are in the Trash
- [ ] No delete on the call being recorded

## Comments

Review fix: only a folder owned by the call (Data/ or Audio/ layout, not the archive root, no other call inside) is moved; otherwise single files. The first version could have trashed a shared legacy archive folder.
