# HR-058: Fit the remote on one screen

The everyday remote was about 1.6 screens tall on a 6.3-inch iPhone. Back and Home sat below Volume and the Buttons/Swipe picker, and Playback and the keyboard needed a scroll. The whole remote sat inside a scroll view, which delays the pressed state, and the header card used a fifth of the screen to say "Connected • TV power unknown". The Opus, Codex and Gemini reviews of December 15, 2026 all ranked this first.

## What changed

- **Layout.** One fixed surface: the status banner (only when something needs a decision), the navigation area, Back/Home/Keyboard/More, playback, then a volume rocker with Mute nearest the thumb. `ViewThatFits` tries pad diameters of 330, 290, 250 and 220 points before falling back to scrolling, so an iPhone SE keeps every control on screen. At accessibility text sizes the pad is 360 points and the remote scrolls.
- **Circular pad.** Each direction owns a quarter of the ring, laid out in its own bounding box with a wedge-shaped content shape, so hit areas never overlap the center OK and each direction's accessibility frame is its own. VoiceOver labels, hints, identifiers and hold-to-repeat are unchanged.
- **Header.** The TV name in the navigation bar is the TV switcher (`myTVsButton`); the connection state sits under it with a symbol and text, never color alone. Power moves to the bar and keeps its confirmation. "Connected" no longer appends "TV power unknown". The connection makes no claim about the screen, and "Screen dark? Turn On TV" still covers that case.
- **Reconnect without a jump.** Recovery actions appear only after the remote has gone three seconds without a connection; until then the header shows the session state (usually "Reconnecting…") and the controls stay in place, disabled. That clock restarts on connection, on returning from the background and when the remote first appears; a brief inactive phase (Control Center, a banner) and the user's own retry or wake leave it alone, so the card neither jumps in on a routine reconnect nor vanishes mid-recovery. VoiceOver announces the controls once, when they are actually on screen, and a remote covered by More Controls stays silent. Pending approval and connected standby show their own cards at once.
- **Feel.** Every control plays a light haptic on touch-down, before the command is sent on release, and a held control ticks on each repeat of that press. The circular swipe surface sends one move per 56 points of travel while the finger is down, re-anchors the other axis on each step so a thumb's arc does not add a sideways move, keeps every step in order behind the previous one, and turns a short flick into one move. Stopping (disconnect, background, switching modes) cancels every queued move and ignores the rest of that touch. The choice between the pad and the swipe surface is a corner button and is remembered.

A touch on the swipe surface is a tap only if it never travelled more than a few points, so a swipe that returns near its start does not also select. At accessibility text sizes the remote scrolls; in swipe mode a drag that starts on the surface stays a swipe, so scroll from the margins.

Large text keeps symbols inside their fixed-size controls (the controls grow instead), and captions wrap. Debug UI-test launches clear the remembered swipe choice so one test cannot change another's starting layout.

## Verification

- `./scripts/gate.sh` phases on the PR head through GitHub CI, plus the affected unit and UI tests locally.
- New UI test `testCircularPadWedgesSendTheirDirections` taps each wedge, the center and two points near wedge boundaries.
- New unit tests cover continuous swipe steps, direction changes mid-drag, the end-of-drag flick and the runaway bound.
- Existing tests now expect "Connected", the header switcher and the mode toggle.
- Simulator review: iPhone 17 Pro (iOS 26.5) and iPhone SE 3rd generation (iOS 18.5); light and dark; accessibility XXXL; connected, reconnecting (before and after the quiet window), offline, standby and pairing. Screenshots are in [evidence/HR-058](evidence/HR-058/).

Physical feel (haptic timing, swipe step size, thumb reach) needs Leon's iPhone with the Q70AA on a TestFlight build.
