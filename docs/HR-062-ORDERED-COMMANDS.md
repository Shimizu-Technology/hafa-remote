# HR-062 Ordered remote commands

## Intent

Keep the pad and volume rocker responsive when a write is slow. Releasing a control should leave at most the click already handed to the transport. A following Select should be the next write.

## Acceptance

- The first activation is one click. A repeat has one physical hold owner, at most one pending slot, and a 250 ms expiry. Lifting, cancelling the press, leaving the remote, backgrounding, disconnecting, or changing TVs invalidates unsent repeats. Native VoiceOver activation issues one tap.
- The session admits remote input in sequence against the presented device key and connection generation. A tap can wait up to three seconds before writing. If it expires while waiting, the session drops it silently and keeps the connection.
- An optional catalog response waits outside the write queue. Samsung still sends discrete Click frames. A timeout after writing begins follows session recovery, and the app never replays an ambiguous write.
- Power-off still commits after its own successful write if the TV closes the socket first. A peer close during an earlier ordinary write still starts recovery.

## Verification

Deterministic coverage parks a write through a burst and release, delays the first preflight, parks the catalog response, expires a queued tap, and lets a timed-out write finish after cancellation. It also exercises the activation path used when VoiceOver has no physical press. The iPhone fixture test holds the pad and the volume rocker, parks each first write, releases the control, and checks the subsequent command trace.

The targeted macOS Swift harness passed 177 tests across the session controller, remote conveniences, and Samsung protocol suites, including the existing HR-061 lifecycle tests. The pull request records the iOS gate and simulator results.

## Samsung Q70AA hardware verification pending

1. On a connected iPhone and Q70AA, open a long navigable TV list. Hold Down for a few seconds, release, and count steps after finger lift. Repeat with the physical remote on the same list. Record each result and verify that Select immediately after release acts on the intended item.
2. Repeat the release check with the volume rocker at a moderate starting level. Record the last change after release using the TV's visible volume indicator.
3. Send a 50-command burst of directional clicks and non-destructive selections. Compare the expected and observed order and count, and record misses, duplicates, and any recovery. Keep household identifiers and credentials out of the evidence.
