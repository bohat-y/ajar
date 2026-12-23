# Release checklist

- [ ] Update `AJAR_VERSION` and `AJAR_BUILD` in [Ajar.mk](../Ajar/Ajar.mk). Keep the bundle ID and signing team stable.
- [ ] Run `make -j 2 test ajar-package-check`. [CI](https://github.com/bohat-y/ajar/actions/workflows/ci.yml) checks tests, the app build and the unpacked ZIP. Version tags must match `v<AJAR_VERSION>`.
- [ ] [Test both desktops](setup.md). Check signed updates, rotated selection, live drawing, stop and disconnect.
- [ ] Sign with Developer ID and submit to [Apple for notarization](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow) using a Keychain profile.
- [ ] Verify the stapled ZIP on a clean Mac before publishing it with its SHA-256 checksum from `build/release/`.

```sh
make ajar-release DEVELOPER_ID="Developer ID Application: NAME (TEAMID)" NOTARY_PROFILE="ajar-notary"
```

The release badge tracks the ad hoc ZIP check. Signing, notarization and publication are manual.
