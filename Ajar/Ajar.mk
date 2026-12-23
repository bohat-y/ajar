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
