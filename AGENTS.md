# FrameStation

A family photo and video library that replaces Synology Photos: a Swift server (Vapor, Postgres) on a Synology NAS, a Python photo analyzer beside it, and SwiftUI apps for iPhone/iPad, Mac and Apple TV. The repository is still named `synology-photos-station`. The live NAS holds the family's real photos.

These rules are for every coding agent that works here.

## Read before changing anything

- `README.md`, "Design notes worth knowing before editing": always.
- `ARCHITECTURE.md`: the design of record. It is long, so find the section for the area you're changing.
- `ALL-PHOTOS.md`, `CURATED-ALBUMS.md`, `NAS-ANALYSIS.md`: for those features. They record decisions Mike already made. Don't reverse one without asking him.
- `DEPLOY.md` for server changes, `SHIPPING.md` for TestFlight.

## Where things are

- `App/`: SwiftUI for all three platforms. `Extensions/BackgroundUpload/`: the iPhone upload extension.
- `Packages/FrameStationAPI/`: wire types shared by the server and the apps. Foundation only.
- `Packages/FrameStationKit/`: API client, sync, cache. Never imports SwiftUI.
- `Server/`: the Vapor service. Migrations are in `Server/Sources/FrameStationServer/Migrations/SQL/`.
- `Analyzer/`: the Python image analyzer.

## Build and test

```bash
swift test --package-path Packages/FrameStationKit
swift build --package-path Server --force-resolved-versions
xcodegen generate
xcodebuild build -project FrameStation.xcodeproj -scheme FrameStation-iOS -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO -quiet
xcodebuild build -project FrameStation.xcodeproj -scheme FrameStation-macOS -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO -quiet
xcodebuild build -project FrameStation.xcodeproj -scheme FrameStation-tvOS -destination 'generic/platform=tvOS Simulator' CODE_SIGNING_ALLOWED=NO -quiet
```

- Code in `App/` is shared, so an app change has to build on all three platforms.
- For server behavior, run the matching `Scripts/smoke-*.sh`. They start their own server and scratch database on this Mac and need the local Postgres that `Scripts/devstack.sh` runs.
- The local server is `127.0.0.1:8099`. Keep it on loopback.

## Hard rules

1. **Leave the live NAS alone.** No `ssh nas`, no requests to its address, no deploys, imports or migrations there, unless Mike asks for that exact step.
2. **This repository is public.** Never commit or quote the NAS hostname or address, invite codes, keys, or family names and photos. The real values live in `DEPLOY.local.md`, `APP-REVIEW.local.md`, `Config/Local.xcconfig`, `.env` and `.claude/settings.local.json`, none of which may be committed. Stage files by name, never with `git add -A` or `git add .`.
3. **Don't push unless Mike says to.** Every push to `main` publishes the server image the NAS pulls.
4. **TestFlight only when Mike asks.** Then use `Scripts/build-number.sh claim` and `Scripts/ship-testflight.sh`, as `SHIPPING.md` says. Never pick or edit a build number by hand.
5. **Change `project.yml`, not the Xcode project.** `FrameStation.xcodeproj` is generated.
6. **Never edit an existing migration.** They are tracked by filename, so an edit never reaches a database that has already run it. Add the next number.
7. **Older apps must keep working.** Installed apps talk to newer servers and newer apps to older ones. Add routes and capabilities rather than changing what existing routes return.
8. **Move Swift versions together:** `.swift-version`, `Server/Dockerfile` and `.github/workflows/ci.yml`.

## If another agent handed you this task

Stay inside the files and scope you were given. Leave your changes uncommitted. Finish by saying what you changed, what you ran, and what you couldn't verify.
