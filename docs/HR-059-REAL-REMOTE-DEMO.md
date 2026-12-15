# HR-059: Run the offline demo on the real remote

The offline demo was its own screen of text buttons ("Up", "Left", "Quieter") that looked nothing like the remote. App Review, the store images and anyone trying the app before pairing saw the weaker design. The Opus and Gemini reviews of December 15, 2026 both flagged it.

## What changed

- `DemoRemoteView` now renders `RemoteControlView` with every action routed to `DemoRemoteModel`. No driver, discovery, network request or credential is involved.
- A compact "Offline Demo" preview sits above the controls: the simulated tiles, volume and the last action. The header reads "Demo TV · Offline demo", so the demo never says "Connected".
- The real keyboard sheet is used. In the demo its result reads "The demo received your text. Nothing was sent to a TV.", and the typed text is not kept after the sheet closes.
- Turning the demo off uses the real power confirmation and standby state; the preview reads "Demo screen off".
- The preview lays tiles out in rows of three, so Up and Down move by a row.
- `RemoteControlView` gains two optional inputs for this: `demoScreen` and `navigationTitle`. The standby status shows the screen's own status text ("Connected" for a real TV).

## Verification

- Demo unit tests (`DemoRemoteTests`) and the support UI suite, including `testOfflineDemoPowerPlaybackTextAndReentry` (now driven through the real remote's controls and keyboard sheet) and `testLargestTextSupportControlsRemainReachable`.
- `testOfflineDemoIsAvailableBeforePairing` and the public build's `testUnpairedHelpAndOfflineDemo` use the real remote's identifiers.
- Evidence in [evidence/HR-059](evidence/HR-059/).

Store images still show the old demo; they are regenerated with the next public candidate.
