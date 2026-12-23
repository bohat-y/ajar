# Ajar preview release

Run Make from the repository root (`PortalProbe`). Update `AJAR_VERSION` and `AJAR_BUILD` in [Ajar.mk](Ajar.mk) together with the README. Keep the bundle ID and signing team stable.

## Pull request checks

[CI](../.github/workflows/ci.yml) runs two jobs on [macOS 15 with Xcode 16.4](https://github.com/actions/runner-images/blob/main/images/macos/macos-15-Readme.md). Reproduce both locally with `make -j 2 test ajar-package-check`. The package check verifies the ad hoc signature and the unpacked ZIP. CI requires no signing secrets and publishes nothing.

## Internal VM preview

1. Quit Ajar on both systems. From a signed-in Terminal run `make ajar-sign`. For multiple identities, pass `SIGN_IDENTITY="Apple Development: …"`. The updater checks the previous signing requirement before replacing the local copy. It keeps a backup under `build/update-*/saved/`.
2. Run `open build/Ajar.app`. Copy `build/Ajar-VM.zip` to the guest as described in the [README](../README.md). Never share the whole build directory.
3. Check pairing, P and C approvals, both live-drawing directions, a rotated text selection, stop and disconnect. Confirm that quitting retires the invitation and a replacement signed build can reuse the grants. Record both OS builds, display scales, failures and any new permission prompts.
4. If signing fails, run `make source-signing-status` in that same Terminal. The existing diagnostic checks the Apple Development identity. A failed keychain lookup alone does not establish that a certificate expired.

## Distribution candidate

Use a Developer ID Application identity and a local Keychain profile configured with [Apple’s notarytool instructions](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow). The following explicit command **submits the app to Apple**. Use only after the paired smoke test.

```sh
make ajar-release DEVELOPER_ID="Developer ID Application: NAME (TEAMID)" NOTARY_PROFILE="ajar-notary"
```

This rebuilds with optimization, signs a temporary copy with hardened runtime and timestamp, waits for [notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution), staples the app, checks the extracted ZIP with Gatekeeper, and writes the architecture-specific archive and SHA-256 checksum under `build/release/`. Test that exact ZIP on a clean Mac before publishing. There is no automatic upload to a public release or tag creation.
