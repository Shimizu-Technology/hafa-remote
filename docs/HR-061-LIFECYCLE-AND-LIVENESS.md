# HR-061 — Foreground reconnect and Samsung socket liveness

## Intent

Keep the remote responsive to rapid lock and unlock events, and remove the connected state when the Samsung WebSocket closes or stops responding. The Home scene consumer applies active and background events in order. The session controller owns the reconnect and cancels it on background before waiting for transport teardown. The current lifecycle generation owns state publication.

Each Samsung socket has its own generation. Reader EOF, a WebSocket close and a TV authorization revocation end that generation. An authenticated incoming frame or pong establishes peer activity. After 15 seconds without peer activity, the app allows three seconds for a pong. Local writes leave both deadlines running. Samsung's port-8001 power observation has a separate three-second expiry and becomes unknown if it expires. The WebSocket can continue serving remote commands during a metadata outage. No iOS background mode is needed.

A socket that closes before Connected is published consumes the existing retry budget. If an earlier pairing attempt is still cleaning up, both user-initiated and automatic connects use that same bounded retry schedule and show Reconnecting while waiting. Each background teardown drains its cancelled work and disconnects in order before a replacement connection can start.

If the socket closes during a power-off write, the controller waits for the local write result. A completed local write defers reconnection until the next foreground return, as in HR-054. A failed write restores normal recovery. Ordinary commands continue to recover immediately on peer loss. A local write does not establish whether the TV powered off.

## Acceptance and verification

| Acceptance | Automated coverage |
| --- | --- |
| Background cancels a parked foreground reconnect, and the next active event can restore the session | The scene consumer publishes Offline between active edges. A cancelled handshake returns late, and overlapping teardown requests disconnect in order. |
| Reader EOF, delegate close and authorization revocation invalidate the socket | EOF during handoff advances through the configured retry delays without emitting Connected. EOF after publication invalidates a queued Connected update. Delegate callbacks close liveness, and revocation rejects a pending app query. |
| A power-off write preserves intentional shutdown across EOF | A parked write settles after the reader closes. A successful write waits for foreground return, while a failed write reconnects normally. An ordinary command still triggers immediate recovery. |
| Both manual and automatic connects recover while pairing cleanup finishes | A busy pairing retries without an intermediate Offline state. |
| Peer monitors follow the connected controller | A later close leaves a command's terminal failure intact. Releasing the controller cancels an in-flight pong and power observation. |
| An old pong cannot make a new socket look healthy | Reconnect the same TV, deliver the old ping callback and let the new socket's deadline expire. |
| Successful writes cannot mask a silent TV | Send commands both before the quiet interval expires and while a pong is pending. An authenticated frame extends the quiet interval and invalidates an earlier expiry. |
| A REST outage can coexist with a responsive remote | Return pongs as port-8001 reads expire and verify power becomes unknown while commands stay available. |

Run `./scripts/gate.sh` on the final commit. The simulator suite includes saved-TV background return through SpringBoard and TV approval instructions. The unit tests use synthetic identities and documentation-range addresses.

## Pending hardware verification on Leon's Q70AA

1. Leave the paired TV and remote open for at least two minutes. Verify the remote stays connected and a volume or direction command works after the idle period.
2. Reboot the TV while the remote is open. Note when the app leaves Connected and when controls work again. Check that the remembered pairing still works.
3. Drop the Wi-Fi link while the remote is open. If available, also temporarily block the TV's route while the phone remains on Wi-Fi to exercise silent loss. Restore the path and time the return to usable controls.
4. Run ten lock and unlock cycles. Include several quick re-locks while the TV is temporarily unreachable, then restore the path. Record whether the next unlock recovers, whether another approval appears and whether any connection status remains stale.
5. Confirm Power Off from the remote. Observe whether the TV powers down, check that the remote leaves Connected without reconnecting on the same foreground visit, then verify that the next foreground return attempts recovery.

Record the app build, iOS version, TV model and firmware, timings and pass or fail for each step. Keep addresses, tokens and device identifiers out of the evidence.
