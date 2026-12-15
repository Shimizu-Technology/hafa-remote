# HR-058 evidence

Simulator captures of the redesigned remote. All TV names and models are synthetic test fixtures.

| File | Device | Scene |
|---|---|---|
| `before-main-602c732.png` | iPhone 17 Pro, iOS 26.5 | The remote on `main` before this change (first screen of a scrolling layout) |
| `connected-light.png` | iPhone 17 Pro, iOS 26.5 | Connected saved TV, light |
| `connected-dark.png` | iPhone 17 Pro, iOS 26.5 | Connected saved TV, dark |
| `reconnecting-quiet-1x.png` | iPhone 17 Pro, iOS 26.5 | First three seconds of a reconnect: header status only, controls in place |
| `reconnecting-slow.png` | iPhone 17 Pro, iOS 26.5 | After the quiet window: recovery actions appear |
| `offline.png` | iPhone 17 Pro, iOS 26.5 | Offline with wake available |
| `standby.png` | iPhone 17 Pro, iOS 26.5 | Connected, TV in standby |
| `largest-text.png` | iPhone 17 Pro, iOS 26.5 | Accessibility XXXL, top of the scrolling fallback |
| `largest-text-scrolled.png` | iPhone 17 Pro, iOS 26.5 | Accessibility XXXL, scrolled: the 2×2 Back/Home/Keyboard/More grid, playback and volume |
| `swipe-mode.png` | iPhone 17 Pro, iOS 26.5 | The circular swipe surface with the mode switch at its corner |
| `iphone-se-1x.png` | iPhone SE (3rd generation), iOS 18.5 | Connected saved TV; every control fits without scrolling |

The two `-1x` captures come from the working build before the final spacing commit; the reconnect window is shorter than an app relaunch through the capture tool, so the quiet state could not be recaptured on the final build. The layout logic they show is unchanged. Every other capture is from the PR head build.
