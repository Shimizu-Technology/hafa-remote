# HR-062 Ordered remote commands

## Intent

Keep the pad and volume rocker responsive when a write is slow. Releasing a control should leave at most the click already handed to the transport. A following Select should be the next write.

## Acceptance

- The first activation is one click. A repeat has one physical hold owner, at most one pending slot, and a 250 ms expiry. Lifting, cancelling the press, leaving the remote, backgrounding, disconnecting, or changing TVs invalidates unsent repeats. A press invalidated mid-hold stays invalid until lift. Native VoiceOver activation issues one tap.
- The session admits remote input in sequence against the presented device key, generation, and connection ID. The three-second tap budget and the 250 ms repeat budget include time already spent in the FIFO. Pre-write expiry drops input silently. If the write takes ownership first, the stale timer is ignored and only the write deadline can trigger send recovery.
- Samsung still sends discrete Click frames. A Samsung catalog frame has the ordinary command write deadline. Cancelling the catalog reader drops an unsent frame or lets an already-started frame run to its write deadline. After the frame completes, the catalog response has its own deadline outside the FIFO. A stalled frame triggers session recovery and the app never replays an ambiguous write.
- Samsung, Sony, and Vizio check write authorization at the transport boundary. A dropped Sony write preserves the focused field and the live session. An unexpected session failure cancels outstanding convenience requests.
- Power-off still commits after its own successful write if the TV closes the socket first. A peer close during an earlier ordinary write still starts recovery.

## Verification

Manual-clock tests exercise both orders of the deadline handoff and expire a repeat still in preflight after it has spent part of its budget in the FIFO. A synthetic Samsung socket parks the outbound catalog frame and verifies that keys still flow after completion or session recovery, including when the reader cancels. Other fixtures park the catalog response, verify transport authorization for all three brands, and check queued-input cancellation and stale-scope rejection across backgrounding, disconnect, same-TV reconnect, and TV switching.

The iPhone fixture holds the pad and the volume rocker with their first writes parked, releases each control, and verifies Select is the next write. Its trace uses a Select after the unparked Up hold to confirm the queue has reached a stable point before recording the baseline. The pull request records the simulator results.

## Samsung Q70AA hardware verification pending

1. On a connected iPhone and Q70AA, open a long navigable TV list. Hold Down for a few seconds, release, and count steps after finger lift. Repeat with the physical remote on the same list. Record each result and verify that Select immediately after release acts on the intended item.
2. Repeat the release check with the volume rocker at a moderate starting level. Record the last change after release using the TV's visible volume indicator.
3. Send a 50-command burst of directional clicks and non-destructive selections. Compare the expected and observed order and count, and record misses, duplicates, and any recovery. Keep household identifiers and credentials out of the evidence.
