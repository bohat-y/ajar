SHELL := /bin/zsh
.DELETE_ON_ERROR:

MIN_OS := 14.2
SWIFTC := xcrun swiftc -swift-version 5 -target $(shell uname -m)-apple-macosx$(MIN_OS) -module-cache-path "$(CURDIR)/build/swift-cache"
SHARED := Geometry.swift Wire.swift
GRID := build/Grid.app/Contents
RECEIVER := build/Receiver.app/Contents
DESKTOP := build/DesktopPortal.app
DRAFT := build/staged/DesktopPortal.app/Contents
AUTO := build/AutoPortal.app
AUTO_STAGE := build/staged/AutoPortal.app
AUTO_CONTENTS := $(AUTO_STAGE)/Contents
REACH_SOURCES := $(SHARED) AppWindow.swift Reach.swift TextReach.swift TextInput.swift SafariReach.swift SafariPanel.swift DragCheck.swift Capture.swift Renderer.swift Selection.swift Portal.swift
PEER_COMMON := PeerWire.swift LocalLink.swift PortalCodec.swift LivePair.swift VMTransport.swift
SOURCE_FILES := $(REACH_SOURCES) $(PEER_COMMON) MetalCrop.swift DrawingPanel.swift LiveDrawing.swift ResizeGlow.swift PortalViewer.swift VMVideoView.swift VMRegion.swift VMWindowDrag.swift VMSafariText.swift VMGuest.swift ShareProbe.swift
VIEWER_FILES := $(SHARED) $(PEER_COMMON) Capture.swift Renderer.swift DragCheck.swift ResizeGlow.swift PortalViewer.swift VMVideoView.swift
SOURCE_APP := build/PortalSource.app
SOURCE_STAGE := build/staged/PortalSource.app
SENDER := $(SOURCE_STAGE)/Contents
VIEWER_APP := build/PortalViewer.app
VIEWER := $(VIEWER_APP)/Contents
DUPLEX := build/PortalDuplex.app/Contents
DUPLEX_FILES := $(SHARED) $(PEER_COMMON) Capture.swift Renderer.swift Grid.swift DragCheck.swift DuplexModel.swift DuplexVideo.swift Duplex.swift
# Only the staged bundle depends on sources. Never relink, edit resources
# in, or re-sign the copy used by the interactive launch targets.
STAGED := build/staged/Portal.app
PORTAL := $(STAGED)/Contents
LIVE := build/Portal.app
PREVIOUS := build/previous/Portal.app
SIGN_IDENTITY ?= Apple Development
VM_SCREEN := $(if $(filter undefined,$(origin SCREEN)),auto,$(SCREEN))
LOG ?= info
SCREEN ?= 0
SECOND ?= $(SCREEN)
OPTIONS ?=

.PHONY: all apps test latency host app reach reach-previous window display verify last-log
.PHONY: signing source-signing-status install-signed install-adhoc stage receiver native
.PHONY: desktop desktop-stage desktop-check
.PHONY: safari-page safari-raw safari safari-stage auto auto-stage safari-previous compatibility
.PHONY: auto-access auto-install-signed
.PHONY: source viewer loopback peer-stage peer-test loopback-check peer-logs peer-compatibility source-install-signed source-signing-check
all: test apps

# UTM exposes only VMShare. Keep the build, private logs, pairing tickets
# and the host-side reader outside the guest-writable directory.
VM_CHECK := build/vm-local/PortalCheck.app
VM_SHARE := build/VMShare
VM_BIN := $(VM_CHECK)/Contents/MacOS/PortalCheck
GUEST := build/vm-local/VMViewer.app
.PHONY: vm-viewer vm-source vm-live-logs vm-live-watch vm-errors vm-errors-watch vm-performance vm-log-test
$(GUEST)/Contents/MacOS/VMViewer: $(VIEWER_FILES) Info.plist.in build/Portal.air Makefile
	@mkdir -p "$(@D)" "$(GUEST)/Contents/Resources"
	@sed -e 's/@NAME@/VMViewer/g' -e 's/@MIN_OS@/$(MIN_OS)/g' Info.plist.in > "$(GUEST)/Contents/Info.plist"
	@plutil -insert NSLocalNetworkUsageDescription -string 'Join a live portal on your UTM host.' "$(GUEST)/Contents/Info.plist"
	xcrun -sdk macosx metallib build/Portal.air -o "$(GUEST)/Contents/Resources/default.metallib"
	$(SWIFTC) $(filter %.swift,$^) -o "$@"
	@codesign --force --sign - "$(GUEST)"
	@codesign --verify --strict "$(GUEST)"

vm-viewer: $(GUEST)/Contents/MacOS/VMViewer
	@set -e; umask 077; mkdir -p "$(VM_SHARE)"; \
	tmp=$$(mktemp -d build/vm-local/export-XXXXXX); trap 'rm -rf "$$tmp"' EXIT; \
	ditto -c -k --norsrc --keepParent "$(GUEST)" "$$tmp/VMViewer.zip"; \
	ditto -x -k "$$tmp/VMViewer.zip" "$$tmp/test"; \
	codesign --verify --strict "$$tmp/test/VMViewer.app"; \
	mv -f "$$tmp/VMViewer.zip" "$(VM_SHARE)/VMViewer.zip"; \
	echo "Copy VMViewer.zip from VMShare to the guest Desktop and expand it there."

# One explicit signed install, then copy that exact app to the VM. The
# ordinary launch commands never compile, install or sign a live bundle.
.PHONY: vm-duplex vm-duplex-kit vm-duplex-export vm-duplex-package-check vm-duplex-check portal-preview
vm-duplex-check: test vm-duplex-package-check build/PortalPreview
	@build/PortalPreview --check

build/PortalPreview: $(SHARED) Grid.swift PeerWire.swift ResizeGlow.swift PortalPreview.swift Makefile
	@mkdir -p build
	$(SWIFTC) -D DUPLEX $(filter %.swift,$^) -o $@

portal-preview: build/PortalPreview
	@$<

vm-duplex-kit: source-install-signed
	@$(MAKE) --no-print-directory vm-duplex-export

vm-duplex-export: EXPORT_APP := $(SOURCE_APP)
vm-duplex-package-check: EXPORT_APP := $(SOURCE_STAGE)
vm-duplex-package-check: source-stage
vm-duplex-export vm-duplex-package-check:
	@set -e; umask 077; mkdir -p build/vm-local; \
	tmp=$$(mktemp -d build/vm-local/duplex-XXXXXX); trap 'rm -rf "$$tmp"' EXIT; \
	[[ "$$(plutil -extract PortalVMDuplex raw -o - "$(EXPORT_APP)/Contents/Info.plist")" == true ]]; \
	ditto -c -k --norsrc --keepParent "$(EXPORT_APP)" "$$tmp/PortalSource.zip"; \
	ditto -x -k "$$tmp/PortalSource.zip" "$$tmp/test"; \
	copy="$$tmp/test/PortalSource.app"; codesign --verify --strict "$$copy"; \
	cmp "$(EXPORT_APP)/Contents/MacOS/PortalSource" "$$copy/Contents/MacOS/PortalSource"; \
	if [[ "$@" == vm-duplex-package-check ]]; then \
	  for feature in PortalVMControl PortalVMWebPress PortalVMLiveDrawing PortalVMReverseDrawing PortalVMInteractivePreview PortalVMLiveMove PortalVMOverlap PortalVMWarmPreview PortalVMContinuous; do \
	    [[ "$$(plutil -extract "$$feature" raw -o - "$$copy/Contents/Info.plist")" == true ]]; \
	  done; \
	fi; \
	if [[ "$@" == vm-duplex-package-check ]]; then echo "PASS two-way staged archive, signature and binary round trip"; exit 0; fi; \
	codesign --verify --strict -R='identifier "local.portalprobe.PortalSource" and anchor apple generic' "$$copy"; \
	mkdir -p "$(VM_SHARE)"; mv -f "$$tmp/PortalSource.zip" "$(VM_SHARE)/PortalSource.zip"; \
	echo "Copy PortalSource.zip to the guest Desktop. Expand there, then open PortalSource.app inside the guest."

vm-duplex: build/VMLogs
vm-duplex vm-source:
	@case "$(LOG)" in info|debug|trace) ;; *) echo "Use LOG=info, LOG=debug or LOG=trace"; exit 1;; esac
	@if [[ "$@" == vm-duplex && "$$(plutil -extract PortalVMDuplex raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" != true ]]; then \
	  echo "Quit PortalSource and run make vm-duplex-kit once for two-way sharing."; exit 1; fi
	@if [[ "$@" == vm-duplex ]]; then \
	  if [[ "$$(plutil -extract PortalVMControl raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" != true ]]; then \
	    echo "Older build without C. Run make vm-duplex-kit and replace the guest copy for combined control."; \
	  elif [[ "$$(plutil -extract PortalVMContinuous raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" == true ]]; then \
	    echo "Host supports continuous live selection. Verify continuous=true on both sides in make vm-errors."; \
	  elif [[ "$$(plutil -extract PortalVMWarmPreview raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" == true ]]; then \
	    echo "Run make vm-duplex-kit and replace the guest copy to keep the picture live through approval."; \
	  elif [[ "$$(plutil -extract PortalVMOverlap raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" == true ]]; then \
	    echo "Run make vm-duplex-kit and replace the guest copy for faster first frames and transparent previews."; \
	  elif [[ "$$(plutil -extract PortalVMLiveMove raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" == true ]]; then \
	    echo "Run make vm-duplex-kit and replace the guest copy for overlap, first preview and Option-drag fixes."; \
	  elif [[ "$$(plutil -extract PortalVMInteractivePreview raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" == true ]]; then \
	    echo "Release-only moves. Run make vm-duplex-kit and update the guest for live dragging."; \
	  elif [[ "$$(plutil -extract PortalVMReverseDrawing raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" == true ]]; then \
	    echo "Previous live build. Run make vm-duplex-kit and update the guest for fast resize, page selection and Safari menus."; \
	  elif [[ "$$(plutil -extract PortalVMLiveDrawing raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" == true ]]; then \
	    echo "Host-only L. Use make vm-duplex-kit and update the guest copy for VM-to-host drawing and editor focus."; \
	  elif [[ "$$(plutil -extract PortalVMWebPress raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" == true ]]; then \
	    echo "Live drawing requires a new vm-duplex-kit on both sides. Regular selection still works."; \
	  else echo "Installed host predates Safari web clicks. Quit PortalSource and run make source-install-signed for host clicks."; fi; fi
	@if [[ "$$(plutil -extract PortalVMText raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" != true ]]; then \
	  echo "Quit PortalSource and run make source-install-signed once for the new VM controls."; exit 1; fi
	@if [[ "$$(plutil -extract PortalVMPageSelection raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" != true ]]; then \
	  echo "Installed T mode is editor-only. Run make source-install-signed for Safari page selection."; fi
	@/sbin/ifconfig bridge100 | grep -q 'inet 192\.168\.64\.1 netmask 0xffffff00' || \
	  { echo "Expected UTM Shared Network on bridge100, 192.168.64.1/24"; exit 1; }
	@codesign --verify --strict -R='identifier "local.portalprobe.PortalSource" and anchor apple generic' "$(SOURCE_APP)"
	@umask 077; mkdir -p logs "$(VM_SHARE)" || exit 1; \
	log="$(CURDIR)/logs/vm-source-$$(date +%Y%m%d-%H%M%S)-$$$$.log"; \
	codesign -d -r- "$(SOURCE_APP)" > "$$log" 2>&1 || exit 1; \
	echo "Choose the matching invite in $(if $(filter vm-duplex,$@),guest PortalSource,VMViewer). Diagnostics in $$log"; \
	echo "Follow the session in a second terminal with make vm-live-watch"; \
	if [[ "$@" == vm-duplex ]]; then \
	  build/VMLogs "$$log" "$(VM_SHARE)" vm-grants-watch & monitor=$$!; \
	  trap 'kill "$$monitor" 2>/dev/null; wait "$$monitor" 2>/dev/null' EXIT; \
	fi; \
	/usr/bin/open -n -g -W --stdout "$$log" "$(CURDIR)/$(SOURCE_APP)" --args "$@" "$(VM_SCREEN)" "$(LOG)"; \
	result=$$?; tail -n 8 "$$log"; exit $$result

build/VMLogs: VMLogs.swift
	@mkdir -p build
	@$(SWIFTC) $< -o "$@"

vm-live-logs vm-live-watch vm-errors vm-errors-watch vm-performance: build/VMLogs
	@$< logs "$(VM_SHARE)" "$@"

vm-log-test: build/VMLogs
	@set -e; tmp=$$(mktemp -d build/logtest-XXXXXX); trap 'rm -rf "$$tmp"' EXIT; \
	printf 'VM waiting for Portal-ABC123.invite\nviewer presentation stalled\n' > "$$tmp/vm-source-1.log"; \
	printf 'joining ABC123 viewer=3 duplex guest log=debug\ndecoded 50x40 pixels\nVM duplex first pointer mapped\n' > "$$tmp/portal-viewer-a.log"; \
	printf 'joining 123456\nwrong run\n' > "$$tmp/portal-viewer-b.log"; \
	ln -s portal-viewer-a.log "$$tmp/portal-viewer-link.log"; \
	$< "$$tmp" "$$tmp" vm-live-logs > "$$tmp/results"; \
	grep -q 'viewer presentation stalled' "$$tmp/results"; \
	[[ $$(grep -c 'decoded 50x40' "$$tmp/results") == 1 ]]; \
	! grep -q 'wrong run' "$$tmp/results" || exit 1; \
	printf 'VM 300ms [warn] Move blocked\nVM 320ms [warn] Move blocked\nVM 400ms [error] Text unavailable\n' >> "$$tmp/vm-source-1.log"; \
	printf 'VM control approved app="TextEdit"\nVM insert readback window=42 seq=3 caret and count verified\nVM press sent window=52 seq=7 role=AXButton\n' >> "$$tmp/portal-viewer-a.log"; \
	printf '42ms [debug] GPU status=4 error=0\n47ms [debug] GPU status=5 error=7\n' >> "$$tmp/portal-viewer-a.log"; \
	$< "$$tmp" "$$tmp" vm-errors > "$$tmp/errors"; \
	grep -q '2× .*Move blocked' "$$tmp/errors"; grep -q 'Text unavailable' "$$tmp/errors"; \
	grep -q 'guest.*VM duplex first pointer mapped' "$$tmp/errors"; \
	printf 'VM drawing capabilities send=true receive=true\nVM performance portalCPU=21%%\n' >> "$$tmp/vm-source-1.log"; \
	printf 'VM waiting for Portal-ABC124.invite\nVM invitation expired\n' > "$$tmp/vm-source-2.log"; \
	printf 'VM drawing first packet id=2 sizeToPacketMs=27\n' >> "$$tmp/vm-source-1.log"; \
	printf 'VM drawing prepare filterMs=47\nVM drawing first id=2 waitMs=1 captureMs=12 encodeMs=9 dragToSendMs=22\nVM performance portalCPU=49%%\n' >> "$$tmp/portal-viewer-a.log"; \
	$< "$$tmp" "$$tmp" vm-performance > "$$tmp/perf"; \
	grep -q 'host.*sizeToPacketMs=27' "$$tmp/perf"; grep -q 'guest.*filterMs=47' "$$tmp/perf"; \
	grep -q 'guest.*dragToSendMs=22' "$$tmp/perf"; \
	grep -q 'host.*portalCPU=21%' "$$tmp/perf"; grep -q 'guest.*portalCPU=49%' "$$tmp/perf"; \
	rm "$$tmp/vm-source-2.log"; \
	grep -q 'guest.*VM control approved' "$$tmp/errors"; grep -q 'guest.*VM insert readback' "$$tmp/errors"; \
	grep -q 'guest.*VM press sent' "$$tmp/errors"; \
	grep -q 'error=7' "$$tmp/errors"; grep -q 'viewer presentation stalled' "$$tmp/errors"; \
	! grep -Eq 'error=0|wrong run|decoded' "$$tmp/errors" || exit 1; \
	printf 'VM duplex remote approved pointer\nVM duplex local approved control\n' > "$$tmp/pair"; \
	$< "$$tmp/pair" "$$tmp" vm-grants > "$$tmp/grants"; \
	grep -q 'VM allows POINTER ONLY' "$$tmp/grants"; grep -q 'press C on the VM' "$$tmp/grants"; \
	printf 'VM duplex local approved control\nVM duplex remote approved control\n' > "$$tmp/pair"; \
	$< "$$tmp/pair" "$$tmp" vm-grants > "$$tmp/grants"; grep -q 'Both sides approved control' "$$tmp/grants"; \
	echo "PASS VM diagnostics match the session, preserve failures and ignore symlinks"
.PHONY: vm-kit vm-logs vm-watch vm-test
$(VM_BIN): VMCheck.swift PeerWire.swift PortalCodec.swift Capture.swift MetalCrop.swift Info.plist.in build/Portal.air Makefile
	@mkdir -p "$(@D)" "$(VM_CHECK)/Contents/Resources"
	@sed -e 's/@NAME@/PortalCheck/g' -e 's/@MIN_OS@/$(MIN_OS)/g' Info.plist.in > "$(VM_CHECK)/Contents/Info.plist"
	xcrun -sdk macosx metallib build/Portal.air -o "$(VM_CHECK)/Contents/Resources/default.metallib"
	$(SWIFTC) $(filter %.swift,$^) -o "$@"
	@codesign --force --sign - "$(VM_CHECK)"
	@codesign --verify --strict "$(VM_CHECK)"

vm-kit: $(VM_BIN)
	@set -e; umask 077; mkdir -p "$(VM_SHARE)"; \
	tmp=$$(mktemp -d build/vm-local/export-XXXXXX); trap 'rm -rf "$$tmp"' EXIT; \
	ditto -c -k --norsrc --keepParent "$(VM_CHECK)" "$$tmp/PortalCheck.zip"; \
	ditto -x -k "$$tmp/PortalCheck.zip" "$$tmp/test"; \
	codesign --verify --strict "$$tmp/test/PortalCheck.app"; \
	mv -f "$$tmp/PortalCheck.zip" "$(VM_SHARE)/PortalCheck.zip"; \
	echo "Share only $(CURDIR)/$(VM_SHARE). Copy PortalCheck.zip to the guest Desktop before expanding it. Save the report in VMShare."

vm-logs vm-watch:
	@last=""; while true; do \
	  files=("$(VM_SHARE)"/portal-check-*.log(.Nom[1])); \
	  if [[ -n "$$files[1]" ]]; then \
	    report=$$(head -c 8192 "$$files[1]" | LC_ALL=C tr -cd '\012\040-\176'); \
	  else report="Waiting for a VM report in $(VM_SHARE)"; fi; \
	  if [[ "$$report" != "$$last" ]]; then printf '%s\n' "$$report"; last="$$report"; fi; \
	  if [[ "$@" == vm-logs ]]; then break; fi; sleep 1; done

vm-test: $(VM_BIN)
	@set -e; tmp=$$(mktemp -d build/vm-local/test-XXXXXX); trap 'rm -rf "$$tmp"' EXIT; \
	"$(VM_BIN)" --check "$$tmp" > "$$tmp/results" || [[ $$? == 1 ]]; \
	$(MAKE) --no-print-directory vm-logs VM_SHARE="$$tmp" > "$$tmp/read"; \
	grep -q 'ms BEGIN PortalCheck' "$$tmp/read"; grep -q 'ms END failures' "$$tmp/read"; \
	[[ $$(grep -Ec 'ms (PASS|FAIL) ' "$$tmp/read") == 4 ]]; \
	"$(VM_BIN)" --check "$$tmp/missing" > "$$tmp/fallback" || [[ $$? == 2 ]]; \
	grep -q '^END failures' "$$tmp/fallback"; grep -q '^Report could not be saved' "$$tmp/fallback"; \
	cat "$$tmp/read"; echo "PASS report delivery, readback and fallback when saving fails"

host: build/Host
	@$<

test: build/Tests peer-test vm-log-test
	@$<

latency: build/Tests
	@$< latency

apps: $(GRID)/MacOS/Grid stage $(LIVE)
	@codesign --verify --strict build/Grid.app
	@codesign --verify --strict "$(LIVE)"

stage: $(PORTAL)/MacOS/Portal
	@codesign --verify --strict "$(STAGED)"
	@echo "Compiled $(STAGED). Existing $(LIVE) stays pinned."

# Bootstrap a new checkout once. An existing app has NO build prerequisites.
ifeq ($(wildcard $(LIVE)),)
$(LIVE): stage
	@test ! -e "$@" && ditto "$(STAGED)" "$@"
endif

signing:
	@for app in "$(LIVE)" "$(PREVIOUS)"; do \
	  if [[ -d "$$app" ]]; then codesign --verify --strict "$$app" && codesign -d -r- "$$app" || exit 1; fi; \
	done
	@security find-identity -v -p codesigning

# Read-only diagnostics. security sees file keychains only, so never use
# these counts to prevent codesign from trying the actual signing operation.
# Exit 44 is errSecItemNotFound (-25300) as an 8-bit process exit status.
define signing_status
	umask 077; mkdir -p logs || exit 1; set -o pipefail; export LC_ALL=C; \
	log="logs/signing-$$(date +%Y%m%d-%H%M%S)-$$$$.log"; \
	if certificates=$$(/usr/bin/security find-certificate -a -c "Apple Development:" 2>/dev/null); then \
	  count=$$(printf '%s\n' "$$certificates" | awk '/^keychain:/ {n++} END {print n+0}'); \
	elif [[ $$? == 44 ]]; then count=0; else count=unknown; fi; \
	/usr/bin/security find-identity -p codesigning 2>/dev/null | \
	  awk -v certs="$$count" -f SigningStatus.awk | tee "$$log"
endef

source-signing-status:
	@$(signing_status)

# Explicit updates only. Work on a copy, verify before switching, and retain
# the old bundle. A missing signing identity never triggers ad hoc fallback.
install-signed install-adhoc: UPDATE_LIVE := $(LIVE)
install-signed install-adhoc: UPDATE_STAGE := $(STAGED)
install-signed install-adhoc: stage
auto-install-signed: UPDATE_LIVE := $(AUTO)
auto-install-signed: UPDATE_STAGE := $(AUTO_STAGE)
auto-install-signed: auto-stage
source-install-signed source-signing-check: UPDATE_LIVE := $(SOURCE_APP)
source-install-signed: UPDATE_STAGE := $(SOURCE_STAGE)
source-install-signed: source-stage
# Probe the installed binary on a disposable copy. No compiler, app launch,
# privacy preflight or install is needed to test the user's login keychain.
source-signing-check: UPDATE_STAGE := $(SOURCE_APP)
install-signed install-adhoc auto-install-signed source-install-signed source-signing-check ajar-install-signed:
	@set -e; temp=$$(mktemp -d build/update-XXXXXX); name="$(notdir $(UPDATE_STAGE))"; \
	new="$$temp/$$name"; saved="$$temp/saved/$$name"; live="$(UPDATE_LIVE)"; \
	trap 'if [[ ! -d "$$temp/saved" ]]; then rm -rf "$$temp"; fi' EXIT; \
	codesign --verify --strict "$(UPDATE_STAGE)"; \
	ditto "$(UPDATE_STAGE)" "$$new"; \
	if [[ "$@" != install-adhoc ]]; then \
	  if ! codesign --force --sign "$(SIGN_IDENTITY)" "$$new"; then \
	    echo "Signing failed. Live app unchanged."; \
	    $(signing_status); exit 1; \
	  fi; \
	  codesign -dvvv "$$new" 2>&1 | grep -q '^Authority=Apple Development:' || \
	    { echo "Expected an Apple Development identity. Live app unchanged."; exit 1; }; \
	  codesign --verify --strict -R='anchor apple generic' "$$new"; \
	else echo "An ad hoc update may need fresh permissions."; fi; \
	codesign --verify --strict -R='identifier "local.portalprobe.$(basename $(notdir $(UPDATE_STAGE)))"' "$$new"; \
	if [[ -e "$$live" ]]; then \
	  codesign --verify --strict "$$live"; \
	  if ! codesign -dv "$$live" 2>&1 | grep -q '^Signature=adhoc'; then \
	    requirement=$$(codesign -d -r- "$$live" 2>&1 | sed -n 's/^.*designated => //p'); \
	    [[ -n "$$requirement" ]] && codesign --verify -R="$$requirement" "$$new" || \
	      { echo "Signing identity changed. Live app unchanged."; exit 1; }; \
	  elif [[ "$@" == source-signing-check ]]; then \
	    echo "Current PortalSource uses ad hoc signing. First migration may require fresh consent."; \
	  elif [[ "$@" != install-adhoc ]]; then \
	    echo "Switching from ad hoc signing. macOS may ask for access again."; \
	  fi; \
	fi; \
	if [[ "$@" == source-signing-check ]]; then \
	  echo "PASS Apple Development signing verified on a temporary copy. Live app unchanged."; exit 0; \
	fi; \
	if [[ -e "$$live" ]]; then \
	  mkdir "$$temp/saved"; mv "$$live" "$$saved"; \
	  echo "Saved prior copy in $$saved"; \
	fi; \
	if ! mv "$$new" "$$live"; then \
	  if [[ -d "$$saved" ]]; then mv "$$saved" "$$live"; fi; exit 1; \
	fi; \
	codesign -d -r- "$$live"

build/Host: Host.swift Makefile
	@mkdir -p build
	$(SWIFTC) $< -o $@

build/Tests: $(SHARED) AppWindow.swift Reach.swift TextReach.swift TextInput.swift SafariReach.swift DragCheck.swift Capture.swift Delivery.swift DesktopInput.swift DesktopCheck.swift Tests.swift Selection.swift VMRegion.swift VMWindowDrag.swift VMSafariText.swift PeerWire.swift LocalLink.swift VMTransport.swift VMGuest.swift DrawingPanel.swift VMTests.swift PortalCodec.swift Makefile
	@mkdir -p build
	$(SWIFTC) $(filter %.swift,$^) -o $@

.PHONY: vm-tls-test
vm-tls-test: build/Tests
	@$< vm-tls

$(GRID)/Info.plist: NAME := Grid
$(RECEIVER)/Info.plist: NAME := Receiver
$(PORTAL)/Info.plist: NAME := Portal
$(DRAFT)/Info.plist: NAME := DesktopPortal
$(AUTO_CONTENTS)/Info.plist: NAME := AutoPortal
$(SENDER)/Info.plist: NAME := PortalSource
$(VIEWER)/Info.plist: NAME := PortalViewer
$(DUPLEX)/Info.plist: NAME := PortalDuplex
$(GRID)/Info.plist $(RECEIVER)/Info.plist $(PORTAL)/Info.plist $(DRAFT)/Info.plist $(AUTO_CONTENTS)/Info.plist $(SENDER)/Info.plist $(VIEWER)/Info.plist $(DUPLEX)/Info.plist: Info.plist.in Makefile
	@mkdir -p "$(@D)/MacOS" "$(@D)/Resources"
	sed -e 's/@NAME@/$(NAME)/g' -e 's/@MIN_OS@/$(MIN_OS)/g' $< > $@
	@if [[ "$(NAME)" == PortalSource ]]; then plutil -insert PortalLivePair -bool YES "$@" && \
	  plutil -insert PortalVMSource -bool YES "$@" && \
	  plutil -insert PortalVMPicker -bool YES "$@" && \
	  plutil -insert PortalVMText -bool YES "$@" && \
	  plutil -insert PortalVMPageSelection -bool YES "$@" && \
	  plutil -insert PortalVMDuplex -bool YES "$@" && \
	  plutil -insert PortalVMControl -bool YES "$@" && \
	  plutil -insert PortalVMWebPress -bool YES "$@" && \
	  plutil -insert PortalVMLiveDrawing -bool YES "$@" && \
	  plutil -insert PortalVMReverseDrawing -bool YES "$@" && \
	  plutil -insert PortalVMInteractivePreview -bool YES "$@" && \
	  plutil -insert PortalVMLiveMove -bool YES "$@" && \
	  plutil -insert PortalVMOverlap -bool YES "$@" && \
	  plutil -insert PortalVMWarmPreview -bool YES "$@" && \
	  plutil -insert PortalVMContinuous -bool YES "$@" && \
	  plutil -insert NSLocalNetworkUsageDescription -string 'Share a confirmed desktop region with the paired UTM viewer.' "$@"; fi
	@plutil -lint $@

build/Portal.air: Portal.metal Makefile
	@mkdir -p build
	xcrun -sdk macosx metal -fmodules-cache-path="$(CURDIR)/build/metal-cache" -mmacosx-version-min=$(MIN_OS) -c $< -o $@

$(PORTAL)/Resources/default.metallib $(DRAFT)/Resources/default.metallib $(AUTO_CONTENTS)/Resources/default.metallib $(SENDER)/Resources/default.metallib $(VIEWER)/Resources/default.metallib $(DUPLEX)/Resources/default.metallib: build/Portal.air
	@mkdir -p $(@D)
	xcrun -sdk macosx metallib $< -o $@

$(GRID)/MacOS/Grid: $(SHARED) Grid.swift $(GRID)/Info.plist
$(RECEIVER)/MacOS/Receiver: $(SHARED) DesktopInput.swift Delivery.swift Receiver.swift $(RECEIVER)/Info.plist
$(DRAFT)/MacOS/DesktopPortal: $(SHARED) AppWindow.swift DesktopInput.swift DragCheck.swift Capture.swift Renderer.swift DesktopPortal.swift $(DRAFT)/Info.plist $(DRAFT)/Resources/default.metallib
$(PORTAL)/MacOS/Portal: $(REACH_SOURCES) $(PORTAL)/Info.plist $(PORTAL)/Resources/default.metallib
$(AUTO_CONTENTS)/MacOS/AutoPortal: $(REACH_SOURCES) $(AUTO_CONTENTS)/Info.plist $(AUTO_CONTENTS)/Resources/default.metallib

$(SENDER)/MacOS/PortalSource: ROLE_FLAGS := -D PEER_SOURCE
$(SENDER)/MacOS/PortalSource: $(SOURCE_FILES) $(SENDER)/Info.plist $(SENDER)/Resources/default.metallib
$(VIEWER)/MacOS/PortalViewer: $(VIEWER_FILES) $(VIEWER)/Info.plist $(VIEWER)/Resources/default.metallib
$(DUPLEX)/MacOS/PortalDuplex: ROLE_FLAGS := -D DUPLEX
$(DUPLEX)/MacOS/PortalDuplex: $(DUPLEX_FILES) $(DUPLEX)/Info.plist $(DUPLEX)/Resources/default.metallib

$(GRID)/MacOS/Grid $(RECEIVER)/MacOS/Receiver $(PORTAL)/MacOS/Portal $(DRAFT)/MacOS/DesktopPortal $(AUTO_CONTENTS)/MacOS/AutoPortal $(SENDER)/MacOS/PortalSource $(VIEWER)/MacOS/PortalViewer $(DUPLEX)/MacOS/PortalDuplex:
	$(SWIFTC) $(ROLE_FLAGS) $(filter %.swift,$^) -o $@
	codesign --force --sign - "$(@D)/../.."

# Two owned scenes, two H.264 connections. No capture or Accessibility.
.PHONY: duplex-build duplex duplex-bot duplex-auto duplex-logs
duplex-build: $(DUPLEX)/MacOS/PortalDuplex
	@codesign --verify --strict "$(DUPLEX)/.."

duplex: DUO_MODE := manual
duplex-bot: DUO_MODE := bot
duplex-auto: DUO_MODE := verify
duplex duplex-bot duplex-auto: duplex-build
	@unsetopt BG_NICE; umask 077; mkdir -p logs || exit 1; \
	dir=$$(mktemp -d "$(CURDIR)/build/duplex-XXXXXX") || exit 1; \
	trap 'rm -f "$$dir/A.ticket" "$$dir/B.ticket"; rmdir "$$dir"' EXIT; \
	id="logs/duplex-$$(date +%Y%m%d-%H%M%S)-$$$$"; layout=single; \
	if [[ "$(SCREEN)" != "$(SECOND)" ]]; then layout=split; fi; \
	echo "Diagnostics in $$id-A.log and $$id-B.log"; \
	app="$(DUPLEX)/MacOS/PortalDuplex"; \
	"$$app" A "$(DUO_MODE)" "$(SCREEN)" "$$layout" "$$dir" > "$$id-A.log" 2>&1 & first=$$!; \
	"$$app" B "$(DUO_MODE)" "$(SECOND)" "$$layout" "$$dir" > "$$id-B.log" 2>&1 & second=$$!; \
	trap 'kill "$$first" "$$second" 2>/dev/null; exit 130' INT TERM; \
	result=0; wait "$$first" || result=1; wait "$$second" || result=1; \
	for log in "$$id-A.log" "$$id-B.log"; do \
	  tail -n 5 "$$log"; \
	  if grep -q '^FAIL' "$$log"; then result=1; fi; \
	  if [[ "$(DUO_MODE)" == verify ]]; then grep -q '^PASS duplex' "$$log" || result=1; fi; \
	done; exit $$result

duplex-logs:
	@files=(logs/duplex-*-A.log(NOn)); \
	if [[ -z "$$files[1]" ]]; then echo "No duplex runs"; exit 0; fi; \
	for log in "$$files[1]" "$$files[1]:s/-A.log/-B.log/"; do echo "$$log"; tail -n 24 "$$log"; done

# Launch the exact same installed app twice. No build, copy or signing step.
.PHONY: duplex-live live-logs live-windows
live-windows: safari-page ReachTest.rtf
	@umask 077; mkdir -p build || exit 1; \
	dir=$$(mktemp -d "$(CURDIR)/build/text-XXXXXX") || exit 1; \
	cp ReachTest.rtf "$$dir/Portal Test.rtf" && /usr/bin/open -b com.apple.TextEdit "$$dir/Portal Test.rtf"

duplex-live:
	@if [[ "$$(plutil -extract PortalLivePair raw -o - "$(SOURCE_APP)/Contents/Info.plist" 2>/dev/null)" != true ]]; then \
	  echo "Installed PortalSource predates live pairs. Quit it and run make source-install-signed once."; exit 1; fi
	@codesign --verify --strict -R='identifier "local.portalprobe.PortalSource" and anchor apple generic' "$(SOURCE_APP)"
	@umask 077; mkdir -p logs || exit 1; \
	run=$$(uuidgen) || exit 1; layout=single; \
	if [[ "$(SCREEN)" != "$(SECOND)" ]]; then layout=split; fi; \
	id="$(CURDIR)/logs/live-$$(date +%Y%m%d-%H%M%S)-$$$$"; \
	for seat in A B; do codesign -d -r- "$(SOURCE_APP)" > "$$id-$$seat.log" 2>&1 || exit 1; done; \
	echo "Select Safari first, then TextEdit. Diagnostics in $$id-A.log and $$id-B.log"; \
	/usr/bin/open -n -W --stdout "$$id-A.log" "$(CURDIR)/$(SOURCE_APP)" --args duplex-live "$(SCREEN)" A "$$run" "$$layout" & first=$$!; \
	/usr/bin/open -n -W --stdout "$$id-B.log" "$(CURDIR)/$(SOURCE_APP)" --args duplex-live "$(SECOND)" B "$$run" "$$layout" & second=$$!; \
	result=0; wait "$$first" || result=1; wait "$$second" || result=1; \
	for log in "$$id-A.log" "$$id-B.log"; do tail -n 6 "$$log"; \
	  grep -q '^peer first presentation acknowledged' "$$log" || result=1; done; exit $$result

live-logs:
	@files=(logs/live-*-A.log(NOn)); \
	if [[ -z "$$files[1]" ]]; then echo "No live pair runs"; exit 0; fi; \
	for log in "$$files[1]" "$$files[1]:s/-A.log/-B.log/"; do echo "$$log"; \
	  grep -E '^(live seat|reach access|source confirmed|peer first|peer presenting|peer decoded)' "$$log" | head -n 10; \
	  grep -E '^(live (app|focus|gesture|received|revoked|peer)|peer final|auto (blocked|move readback|AXPress)|reach text (up|blocked)|.*s decoded=|.*s complete=)' "$$log" | tail -n 24; \
	  tail -n 3 "$$log"; done

# Only the sharing process needs privacy grants. Pin its first verified copy.
.PHONY: source-stage viewer-build
source-stage: $(SENDER)/MacOS/PortalSource
	@codesign --verify --strict "$(SOURCE_STAGE)"

viewer-build: $(VIEWER)/MacOS/PortalViewer
	@codesign --verify --strict "$(VIEWER_APP)"

peer-stage: source-stage viewer-build

ifeq ($(wildcard $(SOURCE_APP)),)
$(SOURCE_APP): source-stage
	@test ! -e "$@" && ditto "$(SOURCE_STAGE)" "$@"
endif

source loopback: RUN_APP := $(SOURCE_APP)
source loopback: $(SOURCE_APP)
loopback viewer: viewer-build
viewer: RUN_APP := $(VIEWER_APP)
source viewer loopback:
	@codesign --verify --strict "$(RUN_APP)"
	@umask 077; mkdir -p logs || exit 1; \
	log="$(CURDIR)/logs/$@-$$(date +%Y%m%d-%H%M%S)-$$$$.log"; \
	codesign -d -r- "$(RUN_APP)" > "$$log" 2>&1 || exit 1; \
	echo "Diagnostics in $$log"; \
	/usr/bin/open -n -W --stdout "$$log" "$(CURDIR)/$(RUN_APP)" --args "$@" "$(SCREEN)"; \
	result=$$?; tail -n 6 "$$log"; exit $$result

peer-logs:
	@for group in check source viewer; do \
	  if [[ "$$group" == source ]]; then files=(logs/(source|loopback)-*.log(Nom)); \
	  elif [[ "$$group" == check ]]; then files=(logs/peer-check-*.log(Nom)); \
	  else files=(logs/viewer-*.log(Nom)); fi; \
	  if [[ -n "$$files[1]" ]]; then echo "$$files[1]"; tail -n 18 "$$files[1]"; fi; \
	done

build/PeerCheckLive: $(SHARED) Grid.swift DragCheck.swift DuplexModel.swift DuplexVideo.swift Capture.swift MetalCrop.swift $(PEER_COMMON) PeerPipeCheck.swift PeerCheckLive.swift Makefile
	@mkdir -p build
	$(SWIFTC) -D DUPLEX $(filter %.swift,$^) -o $@

peer-test: build/PeerCheckLive duplex-check
	@$< protocol

.PHONY: duplex-check
duplex-check: build/PeerCheckLive
	@$< pipes

loopback-check: build/PeerCheckLive viewer-build
	@umask 077; mkdir -p logs || exit 1; set -o pipefail; \
	log="logs/peer-check-$$(date +%Y%m%d-%H%M%S)-$$$$.log"; echo "Diagnostics in $$log"; \
	( result=0; echo "macOS $$(sw_vers -productVersion) $$(sw_vers -buildVersion)"; \
	  for check in codec metal tcp; do echo "Checking $$check"; $< "$$check" || result=1; done; \
	  exit $$result ) 2>&1 | tee "$$log"

receiver: $(RECEIVER)/MacOS/Receiver
	@codesign --verify --strict build/Receiver.app

# Test the same page with two separate transports. The raw comparison
# uses the existing Portal bundle and its normal window confirmation.
safari-page: SafariTest.html
	@/usr/bin/open -b com.apple.Safari "$(CURDIR)/$<"

# Exercise the installed apps without signing, installing or launching a new
# capture process. The host opens its own copy outside the guest-writable share.
.PHONY: vm-drag-page vm-drag-export
vm-drag-export: SafariTest.html
	@set -e; umask 077; mkdir -p build/vm-local "$(VM_SHARE)"; \
	tmp=$$(mktemp -d build/vm-local/drag-XXXXXX); trap 'rm -rf "$$tmp"' EXIT; \
	cp "$<" "$$tmp/PortalDrag.html"; cp "$<" "$$tmp/guest.html"; \
	mv -f "$$tmp/PortalDrag.html" build/vm-local/PortalDrag.html; \
	mv -f "$$tmp/guest.html" "$(VM_SHARE)/PortalDrag.html"; \
	echo "In the VM open VMShare/PortalDrag.html in Safari. Include the moving blue marker on both sides."

vm-drag-page: vm-drag-export
	@/usr/bin/open -b com.apple.Safari "$(CURDIR)/build/vm-local/PortalDrag.html"

safari-raw:
	@echo "Select only the Safari test page. This uses the existing Portal mouse path."
	@$(MAKE) reach OPTIONS=events

safari-stage: auto-stage
auto-stage: $(AUTO_CONTENTS)/MacOS/AutoPortal
	@codesign --verify --strict "$(AUTO_STAGE)"

ifeq ($(wildcard $(AUTO)),)
$(AUTO): auto-stage
	@test ! -e "$@" && ditto "$(AUTO_STAGE)" "$@"
endif

# No prerequisite on $(AUTO). Checking access must never create or launch it.
auto-access:
	@codesign --verify --strict -R='identifier "local.portalprobe.AutoPortal"' "$(AUTO)"
	@codesign -dv -r- "$(AUTO)" 2>&1 | grep -E '^(Executable|Identifier|Signature|TeamIdentifier)=|designated =>'
	@identities=$$(security find-identity -v -p codesigning) && \
	echo "$$identities" | awk '/"Apple Development:/ {n++} END {print "Apple Development identities in keychain files:",n+0}'
	@files=(logs/auto-*.log(NOn[1,5])); \
	if (( $$#files == 0 )); then echo "No AutoPortal launch logs yet."; exit 0; fi; \
	echo "Recent startup checks, newest first (logged values, not live permissions)"; \
	codesign -d -r- "$(AUTO)" 2>&1 | awk ' \
	  FNR == 1 {req = ""; seen = 0} \
	  /^(# )?designated => / {sub(/^(# )?designated => /,""); req = $$0; if (FILENAME == "-") current = req} \
	  /^reach access setup / && !seen { \
	    matchState = (req == "" || current == "") ? "unknown" : (req == current ? "same" : "different"); \
	    print FILENAME, "signing requirement=" matchState, $$6, $$5; seen = 1 \
	  }' - "$$files[@]"

# Keep the signed, manual-mode Safari build available without touching it.
safari-previous:
	@codesign --verify --strict build/SafariProbe.app
	@umask 077; mkdir -p logs || exit 1; \
	log="$(CURDIR)/logs/safari-$$(date +%Y%m%d-%H%M%S)-$$$$.log"; \
	codesign -d -r- build/SafariProbe.app > "$$log" 2>&1 || exit 1; \
	echo "Diagnostics in $$log"; \
	/usr/bin/open -n -W --stdout "$$log" "$(CURDIR)/build/SafariProbe.app" --args safari "$(SCREEN)"

safari: auto
auto: $(AUTO)
	@codesign --verify --strict "$(AUTO)"
	@umask 077; mkdir -p logs || exit 1; \
	log="$(CURDIR)/logs/auto-$$(date +%Y%m%d-%H%M%S)-$$$$.log"; \
	codesign -d -r- "$(AUTO)" > "$$log" 2>&1 || exit 1; \
	echo "Diagnostics in $$log"; \
	/usr/bin/open -n -W --stdout "$$log" "$(CURDIR)/$(AUTO)" --args auto "$(SCREEN)"; \
	result=$$?; tail -n 4 "$$log"; exit $$result

# Independent compiler/SDK pairs, no global xcode-select change. Build
# scratch executables only. Runtime/integration testing still needs two Macs.
DEV15 ?= /Applications/Xcode-16.1.0.app/Contents/Developer
DEV26 ?= /Applications/Xcode.app/Contents/Developer
COMPAT := build/compat
COMPAT_FLAGS = -swift-version 5 -target $(shell uname -m)-apple-macosx$(MIN_OS) -module-cache-path "$(CURDIR)/$(@D)/cache"
$(COMPAT)/15/AutoPortal $(COMPAT)/15/PeerCheck: DEV := $(DEV15)
$(COMPAT)/26/AutoPortal $(COMPAT)/26/PeerCheck: DEV := $(DEV26)
$(COMPAT)/15/AutoPortal $(COMPAT)/26/AutoPortal: $(REACH_SOURCES) Makefile
$(COMPAT)/15/PeerCheck $(COMPAT)/26/PeerCheck: Geometry.swift PeerCheck.swift Makefile
$(COMPAT)/15/AutoPortal $(COMPAT)/26/AutoPortal $(COMPAT)/15/PeerCheck $(COMPAT)/26/PeerCheck:
	@mkdir -p "$(@D)"
	DEVELOPER_DIR="$(DEV)" xcrun --sdk macosx swiftc $(COMPAT_FLAGS) $(filter %.swift,$^) -o "$@"
	@xcrun vtool -show-build "$@" | grep -E 'minos|sdk '

compatibility: $(COMPAT)/15/AutoPortal $(COMPAT)/26/AutoPortal $(COMPAT)/15/PeerCheck $(COMPAT)/26/PeerCheck
	@echo "Single runtime $$(sw_vers -productVersion), SDK 15 source to SDK 26 viewer"
	@$(COMPAT)/15/PeerCheck $(COMPAT)/26/PeerCheck
	@echo "SDK 26 source to SDK 15 viewer"
	@$(COMPAT)/26/PeerCheck $(COMPAT)/15/PeerCheck

$(COMPAT)/15/PortalSource $(COMPAT)/15/PortalViewer $(COMPAT)/15/PortalDuplex: DEV := $(DEV15)
$(COMPAT)/26/PortalSource $(COMPAT)/26/PortalViewer $(COMPAT)/26/PortalDuplex: DEV := $(DEV26)
$(COMPAT)/15/PortalSource $(COMPAT)/26/PortalSource: ROLE_FLAGS := -D PEER_SOURCE
$(COMPAT)/15/PortalDuplex $(COMPAT)/26/PortalDuplex: ROLE_FLAGS := -D DUPLEX
$(COMPAT)/15/PortalDuplex $(COMPAT)/26/PortalDuplex: $(DUPLEX_FILES) Makefile
$(COMPAT)/15/PortalSource $(COMPAT)/26/PortalSource: $(SOURCE_FILES) Makefile
$(COMPAT)/15/PortalViewer $(COMPAT)/26/PortalViewer: $(VIEWER_FILES) Makefile
$(COMPAT)/15/PortalSource $(COMPAT)/15/PortalViewer $(COMPAT)/26/PortalSource $(COMPAT)/26/PortalViewer $(COMPAT)/15/PortalDuplex $(COMPAT)/26/PortalDuplex:
	@mkdir -p "$(@D)"
	DEVELOPER_DIR="$(DEV)" xcrun --sdk macosx swiftc $(COMPAT_FLAGS) $(ROLE_FLAGS) $(filter %.swift,$^) -o "$@"
	@xcrun vtool -show-build "$@" | grep -E 'minos|sdk '

peer-compatibility: $(COMPAT)/15/PortalSource $(COMPAT)/15/PortalViewer $(COMPAT)/26/PortalSource $(COMPAT)/26/PortalViewer $(COMPAT)/15/PortalDuplex $(COMPAT)/26/PortalDuplex

# Give this capture experiment its own stable bundle. Neither target touches Portal.app.
desktop-stage: $(DRAFT)/MacOS/DesktopPortal
	@codesign --verify --strict "$(DRAFT)/.."

ifeq ($(wildcard $(DESKTOP)),)
$(DESKTOP): desktop-stage
	@test ! -e "$@" && ditto "$(DRAFT)/.." "$@"
endif

build/DesktopCheck: DesktopCheck.swift Makefile
	@mkdir -p build
	$(SWIFTC) -D DESKTOP_CHECK -parse-as-library $< -o $@

desktop-check: build/DesktopCheck
	@files=(logs/desktop-*.log(Nom)); log="$(LOG)"; \
	if [[ -z "$$log" ]]; then log="$$files[1]"; fi; \
	if [[ ! -f "$$log" ]]; then echo "No desktop run found"; exit 1; fi; \
	echo "$$log"; $< "$$log"

desktop: receiver $(DESKTOP) build/DesktopCheck
	@codesign --verify --strict "$(DESKTOP)"
	@umask 077; mkdir -p logs || exit 1; \
	log="$(CURDIR)/logs/desktop-$$(date +%Y%m%d-%H%M%S)-$$$$.log"; \
	codesign -d -r- "$(DESKTOP)" > "$$log" 2>&1 || exit 1; \
	echo "Diagnostics in $$log"; \
	/usr/bin/open -n -W --stdout "$$log" "$(CURDIR)/$(DESKTOP)" --args "$(SCREEN)"; \
	result=$$?; tail -n 4 "$$log"; \
	if [[ $$result == 0 ]] && grep -q '^receiver ready ' "$$log"; then build/DesktopCheck "$$log"; else exit $$result; fi

# Test event delivery using the existing Portal. Never build it from here.
native: receiver
	@codesign --verify --strict "$(LIVE)"
	@umask 077; mkdir -p logs || exit 1; \
	id="$$(date +%Y%m%d-%H%M%S)-$$$$"; \
	src="$(CURDIR)/logs/native-$$id.log"; sender="$(CURDIR)/logs/reach-$$id.log"; \
	codesign -d -r- "$(LIVE)" > "$$sender" 2>&1 || exit 1; \
	echo "Receiver log $$src"; echo "Portal log $$sender"; \
	$(RECEIVER)/MacOS/Receiver "$(SCREEN)" "$$sender" "$(firstword $(filter raw corrected,$(OPTIONS)) routed)" > "$$src" 2>&1; \
	result=$$?; tail -n 3 "$$src"; exit $$result

# Keep the live terminal still in case it is inside a display selection.
verify: override OPTIONS := verify
app reach: $(LIVE)
window display verify: $(LIVE) $(GRID)/MacOS/Grid
# Launch the interactive probe as the app bundle, so users can grant access
# to this copy of Portal. Create the private log before passing it to open.
reach: RUN_APP := $(LIVE)
reach-previous: RUN_APP := $(PREVIOUS)
reach-previous: check-previous
.PHONY: check-previous
check-previous:
	@codesign --verify --strict -R='cdhash H"ca51bf1849a45b7e3f14315098a1d46c207b31ef"' "$(PREVIOUS)" || \
	  { echo "The original 03:20 build is missing or changed. No app launched."; exit 1; }
reach reach-previous:
	@codesign --verify --strict "$(RUN_APP)"
	@umask 077; mkdir -p logs || exit 1; \
	log="$(CURDIR)/logs/reach-$$(date +%Y%m%d-%H%M%S)-$$$$.log"; \
	codesign -d -r- "$(RUN_APP)" > "$$log" 2>&1 || exit 1; echo "Diagnostics in $$log"; \
	/usr/bin/open -n -W --stdout "$$log" "$(CURDIR)/$(RUN_APP)" --args reach "$(SCREEN)" $(OPTIONS); \
	result=$$?; tail -n 3 "$$log"; exit $$result

app window display verify:
	@umask 077; mkdir -p logs || exit 1; \
	log="logs/$@-$$(date +%Y%m%d-%H%M%S)-$$$$.log"; \
	echo "Diagnostics in $$log"; \
	{ echo "Run $@ screen=$(SCREEN) options=$(OPTIONS) $$(date -u)"; \
	  $(LIVE)/Contents/MacOS/Portal $(if $(filter verify,$@),window,$@) "$(SCREEN)" $(OPTIONS); \
	} > "$$log" 2>&1; result=$$?; tail -n 3 "$$log"; \
	if [[ $@ == verify && $$result == 0 ]]; then grep -q '^VERIFY PASS' "$$log" || exit 1; fi; \
	exit $$result

last-log:
	@files=(logs/*.log(Nom)); \
	if [[ -z "$$files[1]" ]]; then echo "No run logs yet"; exit 0; fi; \
	if [[ "$$files[1]" == logs/(native|reach)-* ]]; then \
	  pair=$$(basename "$$files[1]" | sed -E 's/^(native|reach)-//'); \
	  if [[ -f "logs/native-$$pair" ]]; then \
	    echo "logs/native-$$pair"; \
	    awk '/^receiver (ready|direct|session|sender|launch|route |handler |window down|tracking session)/ || /^No accessible display/ || \
	         (/^receiver queue (down|up) / && /sourcePID [1-9]/) {print}' "logs/native-$$pair"; \
	    if [[ -f "logs/reach-$$pair" ]]; then files[1]="logs/reach-$$pair"; fi; \
	  fi; \
	fi; \
	echo "$$files[1]"; \
	if [[ "$$files[1]" == logs/(safari|auto)-* ]]; then \
	  awk '/^auto |^safari |^source confirmed |^reach (access |text |request )|^presenting |^picker rejected/ {print}' "$$files[1]"; \
	  tail -n 3 "$$files[1]"; \
	elif [[ "$$files[1]" == logs/desktop-* ]]; then \
	  awk '/^desktop |^receiver (ready|desktop|tracking|session end)|^buffer |^No accessible display|^[0-9.]+s complete=/ {print}' "$$files[1]"; \
	elif [[ "$$files[1]" == logs/(reach|app)-* ]]; then \
	  awk '{delete last[NR-2]} \
	       /designated => |^Run |^source |^app window |^reach (access |request |input )/ {print; next} \
	       /^reach |^presenting |^app cursor |^picker rejected/ {events[++n]=$$0; next} \
	       {last[NR]=$$0} \
	       END {for(i=(n>10?n-9:1);i<=n;i++) print events[i]; \
	            for(i=NR-1;i<=NR;i++) if(i in last) print last[i]}' "$$files[1]"; \
	else tail -n 12 "$$files[1]"; fi

include Ajar/Ajar.mk
