# HR-068 — Internal TestFlight build 1.0 (13)

On December 16, 2026 at 01:38 UTC, an authenticated, read-only App Store Connect check for app `6808899369` found 12 builds for version 1.0 (1–12), all `VALID`. The 12 upload records covered the same numbers and were all `COMPLETE`. Build 13 was the next unused number at the time of the check. [Build inventory API](https://developer.apple.com/documentation/appstoreconnectapi/get-v1-builds) · [Upload inventory API](https://developer.apple.com/documentation/appstoreconnectapi/get-v1-apps-_id_-builduploads)

Phase 1 sets the internal app and Control Center extension to build 13. The public app and extension stay at build 12. The December 16 authorization covers household testing through the existing internal TestFlight group.

## Phase 2 after merge

1. Verify the exact merged commit on `main` in a clean checkout and run the release gate. Archive and export 1.0 (13) with `--audience internal`.
2. Run strict internal preflight on the signed archive and the exact export. Confirm the app and extension both carry build 13 and the export is Internal Only.
3. Recheck the build inventory and existing internal group's distribution before uploading. Deliver through the existing internal-only path using the authorized credentials and retain the upload receipt privately.
4. Verify that Apple reports 1.0 (13) as `VALID` and `INTERNAL_ONLY`, then confirm availability in the existing household testing group.
