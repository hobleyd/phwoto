# Phwoto

An iPhone and iPad Home Screen widget that cycles through all your photos, or only the ones matching a search.

- Search by what's in the photo ("dog", "beach"), album, month, year or place. Every word must match. Suggestions with photo counts drop down as you type.
- Shuffle, newest first or oldest first. Every matching photo is shown before any repeats.
- Changes every 5 minutes to once a day, with a button to skip ahead.

iOS doesn't let apps use the Photos app's own search, so Phwoto builds its own index on the device with Apple's Vision framework. Photos are never uploaded. Approximate photo locations are sent to Apple to look up place names.

## Building

Needs Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen). To use your own Apple developer account, change `DEVELOPMENT_TEAM`, the bundle identifiers and the app group in `project.yml`, and the matching identifiers in the source.

```bash
xcodegen generate
open Phwoto.xcodeproj
```

## Releasing

Every push to `main` runs the unit tests and uploads a build to TestFlight (`.github/workflows/release.yml`). The build number is the workflow's run number. Raise `MARKETING_VERSION` in `project.yml` for a new version.

## Layout

- `App`: the app, which scans the library and builds the index
- `Widget`: the widget and its settings
- `Shared`: the index, rotation schedule and photo loading
- `Tests`, `UITests`: unit tests, and a test that adds the widget to a simulator's Home Screen
