---
name: package-evergreen
description: Build and verify Evergreen.app, its bundled Swift CLI, and its release ZIP. Use for local packaging, signing, notarization, or release workflow changes.
---

# Package Evergreen

Run from the repository root with Xcode and the macOS 26 SDK or newer. Follow `scripts/build-app.sh` for bundle assembly and `.github/workflows/release.yml` for release signing and publication. Read the artifact version with `./scripts/version`.

1. Run `swift test --package-path app` and `./scripts/build-app.sh`. Use the ad-hoc-signed `.build/Evergreen Dev.app` for local QA. Pass `--release` to build `.build/Evergreen.app` and `.build/dist/Evergreen-<version>.zip`.
2. Set `app` to the bundle path being verified. Read the executable name with `name="$(plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist")"`. Run `codesign --verify --deep --strict --verbose=2 "$app"`, `lipo -archs "$app/Contents/MacOS/$name"` (expect arm64 and x86_64), and `xcrun vtool -show-build "$app/Contents/MacOS/$name"` (check the SDK version).
3. Check the packaged CLI with `env -i PATH=/usr/bin:/bin "$app/Contents/Helpers/evergreen" status --config "$(mktemp -d)/config.json" --state-dir "$(mktemp -d)"`. For a release build, check the ZIP with `unzip -t` using its exact versioned path.
4. For a requested distribution build, use the existing Developer ID signing identity and configured notary profile. Verify the stapled result with `xcrun stapler validate .build/Evergreen.app`. Keep signing credentials in the configured keychain or CI secrets.

Use the packaged output for local QA. The release workflow publishes on a matching push to main or an authorized manual dispatch with publish enabled on main; it creates the stable release tag itself. Do not push a tag as a release mechanism. Replacing the installed copy or triggering a public release changes the user’s machine or distribution, so keep those actions within the user’s requested scope. When replacing an installed bundle, preserve its bundle ID and leave its preferences, config, and state in place.
