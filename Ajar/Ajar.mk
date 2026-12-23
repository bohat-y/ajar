AJAR_VERSION := 0.1.0
AJAR_BUILD := 1
AJAR := build/staged/Ajar.app
AJAR_BIN := $(AJAR)/Contents/MacOS/Ajar
AJAR_PLIST := $(AJAR)/Contents/Info.plist

.PHONY: ajar ajar-check
ajar: ajar-check
	@echo "Preview built at $(AJAR). Use make ajar-sign before granting permissions."

build/Ajar.icns: Design/LogoConcepts/02-overlap.png Ajar/Iconset.swift Ajar/Ajar.mk
	@mkdir -p build
	xcrun swift -module-cache-path "$(CURDIR)/build/swift-cache" Ajar/Iconset.swift "$<" "$@"

$(AJAR_BIN): $(SOURCE_FILES) Ajar/Launcher.swift Info.plist.in Makefile Ajar/Ajar.mk build/Portal.air build/Ajar.icns
	@mkdir -p "$(@D)" "$(AJAR)/Contents/Resources"
	sed -e 's/@NAME@/Ajar/g' -e 's/@MIN_OS@/$(MIN_OS)/g' Info.plist.in > "$(AJAR_PLIST)"
	plutil -insert CFBundleDisplayName -string Ajar "$(AJAR_PLIST)"
	plutil -insert CFBundleIconFile -string Ajar.icns "$(AJAR_PLIST)"
	plutil -insert CFBundleShortVersionString -string "$(AJAR_VERSION)" "$(AJAR_PLIST)"
	plutil -insert CFBundleVersion -string "$(AJAR_BUILD)" "$(AJAR_PLIST)"
	plutil -insert NSLocalNetworkUsageDescription -string 'Connect to your paired macOS VM to share selected screen regions.' "$(AJAR_PLIST)"
	cp build/Ajar.icns "$(AJAR)/Contents/Resources/"
	xcrun -sdk macosx metallib build/Portal.air -o "$(AJAR)/Contents/Resources/default.metallib"
	$(SWIFTC) -D AJAR -D PEER_SOURCE $(filter %.swift,$^) -o "$@"
	codesign --force --sign - "$(AJAR)"

ajar-check: $(AJAR_BIN)
	plutil -lint "$(AJAR_PLIST)"
	@test "$$(plutil -extract CFBundleIdentifier raw "$(AJAR_PLIST)")" = local.portalprobe.Ajar
	@test "$$(plutil -extract CFBundleShortVersionString raw "$(AJAR_PLIST)")" = "$(AJAR_VERSION)"
	@test -s "$(AJAR)/Contents/Resources/default.metallib"
	@test -s "$(AJAR)/Contents/Resources/Ajar.icns"
	codesign --verify --strict "$(AJAR)"
	@echo "PASS Ajar $(AJAR_VERSION) ($(AJAR_BUILD)) bundle, icon, shaders and signature"

# Use the same backup, requirement comparison and no-fallback updater as
# PortalSource, with a different app path and designated requirement.
.PHONY: ajar-install-signed ajar-sign ajar-package-check ajar-release
ajar-install-signed: UPDATE_STAGE := $(AJAR)
ajar-install-signed: UPDATE_LIVE := build/Ajar.app
ajar-install-signed: ajar-check

ajar-sign: ajar-install-signed
	@set -e; temp=$$(mktemp -d build/ajar-kit-XXXXXX); trap 'rm -rf "$$temp"' EXIT; \
	ditto -c -k --keepParent build/Ajar.app "$$temp/Ajar-VM.zip"; \
	ditto -x -k "$$temp/Ajar-VM.zip" "$$temp/unpacked"; \
	codesign --verify --strict -R='identifier "local.portalprobe.Ajar" and anchor apple generic' "$$temp/unpacked/Ajar.app"; \
	mv "$$temp/Ajar-VM.zip" build/Ajar-VM.zip; \
	echo "Host build/Ajar.app • guest build/Ajar-VM.zip"

ajar-package-check: ajar-check
	@set -e; temp=$$(mktemp -d build/ajar-check-XXXXXX); trap 'rm -rf "$$temp"' EXIT; \
	ditto -c -k --keepParent "$(AJAR)" "$$temp/check.zip"; \
	ditto -x -k "$$temp/check.zip" "$$temp/unpacked"; \
	codesign --verify --strict -R='identifier "local.portalprobe.Ajar"' "$$temp/unpacked/Ajar.app"; \
	test -x "$$temp/unpacked/Ajar.app/Contents/MacOS/Ajar"; \
	echo "PASS Ajar archive round trip"

# Manual distribution only. The profile is a Keychain reference.
ajar-release: ajar-check
	@test -n "$(DEVELOPER_ID)" && test -n "$(NOTARY_PROFILE)" || \
	  { echo "Set DEVELOPER_ID and NOTARY_PROFILE. No submission made."; exit 1; }
	@set -e; temp=$$(mktemp -d build/ajar-dist-XXXXXX); trap 'rm -rf "$$temp"' EXIT; \
	app="$$temp/Ajar.app"; archive="Ajar-$(AJAR_VERSION)-$(shell uname -m).zip"; \
	ditto "$(AJAR)" "$$app"; \
	$(SWIFTC) -O -D AJAR -D PEER_SOURCE $(SOURCE_FILES) Ajar/Launcher.swift -o "$$app/Contents/MacOS/Ajar"; \
	codesign --force --options runtime --timestamp --sign "$(DEVELOPER_ID)" "$$app"; \
	codesign --verify --strict -R='identifier "local.portalprobe.Ajar" and anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$$app"; \
	ditto -c -k --keepParent "$$app" "$$temp/submit.zip"; \
	xcrun notarytool submit "$$temp/submit.zip" --keychain-profile "$(NOTARY_PROFILE)" --wait; \
	xcrun stapler staple "$$app"; xcrun stapler validate "$$app"; \
	ditto -c -k --keepParent "$$app" "$$temp/$$archive"; \
	ditto -x -k "$$temp/$$archive" "$$temp/unpacked"; \
	codesign --verify --strict "$$temp/unpacked/Ajar.app"; \
	spctl --assess --type execute "$$temp/unpacked/Ajar.app"; \
	mkdir -p build/release; mv "$$temp/$$archive" build/release/; \
	cd build/release; shasum -a 256 "$$archive" > "$$archive.sha256"; cat "$$archive.sha256"
