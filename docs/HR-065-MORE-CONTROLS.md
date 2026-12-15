# HR-065: Tidy More Controls

The Opus and Gemini reviews of December 15, 2026 found three problems on the More Controls screen: the number pad ran 0, 1, 2 … 9 instead of phone order; favorite apps sat below inputs, channels and digits; and the whole screen was disabled for up to ten seconds while a TV app or input list loaded.

## What changed

- **Favorites lead.** Favorite Apps is the first section. The full list of apps reported by the TV (or Vizio's "Save Current TV App") stays below the everyday controls.
- **Phone keypad.** Digits are laid out 1–2–3, 4–5–6, 7–8–9, with 0 centered on the last row.
- **Loading stays local.** While apps or inputs load, a progress row appears in that section and only the actions that start another request (refresh, launch, save current app) wait. Inputs, channels, the guide and digits stay usable; their key presses keep their order. The screen still disables everything while the TV is disconnected.

## Verification

- The convenience UI suite passes, including a new keypad-order check (1 left of 3 on one row; 0 below 8 in the same column) and the favorites flow with favorites at the top.
- `RemoteConvenienceTests` pass.
- Evidence in [evidence/HR-065](evidence/HR-065/).
