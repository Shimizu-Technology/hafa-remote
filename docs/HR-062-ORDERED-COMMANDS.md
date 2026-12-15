# HR-062 Ordered remote commands

## Intent

Keep the pad and volume rocker responsive when a write is slow. Releasing a control should leave at most the click already handed to the transport. A following Select should be the next write.

## Acceptance

- The first activation is one click. A repeat has one physical hold owner, at most one pending slot, and a 250 ms expiry. Lifting, cancelling the press, leaving the remote, backgrounding, disconnecting, or changing TVs invalidates unsent repeats. An invalidated hold suppresses physical repeats until the next press. Disappearance resets the hold, and VoiceOver always sends a single tap.
- The session admits remote input in sequence against the presented device key, generation, and connection ID. The three-second tap budget and the 250 ms repeat budget include time spent in the FIFO. Ordinary expired input drops silently. An expired convenience request reports that it was never sent. Vizio input selection checks the three-second age at transaction start and uses its ten-second deadline for the two metadata reads and the PUT.
- Once the transport claims a write, caller cancellation leaves the write in the FIFO until it finishes or its deadline triggers session recovery. The rule covers all three brands, including Samsung commands, the two-frame text send, app launches, and catalog frames. The Samsung and Sony socket waits can unwind at the deadline even when a send callback stalls. Vizio uses cancellable HTTPS requests under the session deadline. Recovery does not replay ambiguous writes.
- Samsung still sends discrete Click frames. The catalog frame uses the command write deadline. After the frame completes, the catalog response has an independent deadline outside the FIFO.
- Samsung, Sony, and Vizio check write authorization at the transport boundary. A dropped Sony write preserves the focused field and the live session. An unexpected session failure cancels outstanding convenience requests.
- Power-off still commits after its own successful write if the TV closes the socket first. A peer close during an earlier ordinary write still starts recovery.

## Verification

Manual-clock tests exercise both orders of the deadline handoff and expire a repeat still in preflight after it has spent part of its budget in the FIFO. A synthetic Samsung socket parks the catalog, launch, key, and text sends. Subsequent keys reach the socket after the original write completes or the session recovers, including when the caller cancels and the old callback stays parked. The fixtures also check that a queued launch that expires reports that it was never sent, a Vizio input switch reaches its PUT after 3.1 seconds on the command age clock, and the Samsung launch frame checks authorization before touching the socket. Other cases verify stale-scope rejection across backgrounding, disconnect, same-TV reconnect, and TV switching.

The iPhone fixture holds the pad and the volume rocker with their first writes parked, releases each control, and verifies Select is the next write. Its trace uses a Select after the unparked Up hold to confirm the queue has reached a stable point before recording the baseline. The pull request records the simulator results.

## Samsung Q70AA hardware verification pending

1. On a connected iPhone and Q70AA, open a long navigable TV list. Hold Down for a few seconds, release, and count steps after finger lift. Repeat with the physical remote on the same list. Record each result and verify that Select immediately after release acts on the intended item.
2. Repeat the release check with the volume rocker at a moderate starting level. Record the last change after release using the TV's visible volume indicator.
3. Send a 50-command burst of directional clicks and non-destructive selections. Compare the expected and observed order and count, and record misses, duplicates, and any recovery. Keep household identifiers and credentials out of the evidence.
