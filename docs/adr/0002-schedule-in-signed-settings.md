# ADR 0002: The schedule is a signed setting

- **Status:** Accepted
- **Date:** 2026-12-03

## Context

An organiser wants to prepare a day of Q&As (one per talk) and forget about them: each opens
when its talk starts and closes when it ends. There is no server that could flip a switch.

## Decision

- `session.config` and `session.create` carry `opensAt` and `closesAt`: whole milliseconds since
  1970, 0 (or absent) for none. They fold like every other setting, last write wins per field,
  from an owner or admin only.
- Nobody has to be online at the start or the end. Every device works out the phase from these
  settings and its own clock: `closed` (switched off by hand, which wins), `ended`, `scheduled`,
  `open`. The rule is `sessionPhase()` in both engines.
- The fold doesn't drop questions by time. Apps refuse to ask outside the open window, but a
  late or early question from a device with a wrong clock still shows, and a moderator can hide
  it. Judging by the author's clock would be enforcement in appearance only.
- `createSessions` makes many sessions in one go. Their settings travel in `session.create`, so a
  planned room costs one message (plus the display name and a moderator link, when used).

## Consequences

- A participant can only join while someone who has the room is online (or its messages are still
  in a Store). For a day planned ahead, keep one Basecamp or a headless hub running with the rooms:
  `joinLinks` takes all the links at once.
- A device with a wrong clock opens or closes the room at the wrong moment, for itself only.
- Older clients ignore the schedule: they see an open room from the start.
