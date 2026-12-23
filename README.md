<img src="Design/LogoConcepts/02-overlap.png" width="104" alt="Ajar, two overlapping panes of glass">

# Ajar

**0.1.0 preview · macOS 14.2+ · Apple silicon host and UTM guest**

Draw a region on each desktop. Each person sees a live, rotatable view of the other region and can point into it with a separate cursor. The owner chooses whether to allow supported actions in Safari and TextEdit. This first build targets a trusted macOS VM on the same Mac.

## Build and run

Use Xcode with the macOS SDK and Metal compiler. The Makefile builds for the current Mac’s architecture. Run these commands from this directory.

```sh
make -j 2 test ajar-package-check
make ajar-sign
open build/Ajar.app
```

`ajar-check` builds an ad hoc copy under `build/staged/` for validation. Use the signed copy for desktop tests. Ajar uses its own ID, `local.portalprobe.Ajar`. Expect a separate Screen Recording grant on each Mac and optional Accessibility for control. Keep the same signing identity and app location across updates. No need to revoke the existing PortalSource grants.

1. Use UTM shared networking with host address `192.168.64.1`. Share a dedicated, writable **VMShare** directory only with the trusted guest. Both systems need Metal and a logged-in desktop.
2. Copy the signed `build/Ajar-VM.zip` into that folder. Inside the VM, copy the ZIP to the Desktop **before expanding**. Keep the guest app at a consistent local path. Use the same build at both ends.
3. Choose **Host on this Mac** and select that folder. Choose **Join from VM** in the guest and open the matching `Portal-….invite` within three minutes. The invitation contains a session secret. Keep it private.
4. Draw over a test document on one display per side. **P** approves pointer sharing. **C** enables the offered controls within the confirmed scope. Try selecting a word, rotating with **+10°**, then dragging again. Check the original and the returned image.
5. **Esc** cancels the picker. Use **Stop** in the portal or **⌘Q** to end the session. Relaunch for a new session.

**Live drawing is opt-in.** Pressing **L** before a drag sends pixels as you draw, before confirmation. Press **L** again to stop the preview. Excluding Ajar and the host UTM window can reveal windows behind them. Guest diagnostics appear beside the invitation and may include app names and geometry. Keep logs local.

## Milestones

| Stage | Status | Exit test |
| --- | --- | --- |
| Local portal | Prototype | Map a drag through a rotated crop into a cooperating app. |
| Two-way VM | Prototype | Share both ways, approve each region independently, and verify pointer and scoped actions. |
| 0.1.0 preview | Packaging | Launch Ajar on both systems, verify the signed update path and run the paired smoke test above. |
| 0.2 | Planned | Verify selection, window movement, live resize latency and disconnect recovery across macOS 15 and 26. |
| Two physical Macs | Planned | Pair over a LAN without VMShare, revoke access and reject stale input. |
| Public download | Pending | Validate a notarized build on a clean Mac and document measured compatibility. |

See the [release checklist](Ajar/Release.md) for CI, development signing, VM testing and notarization.

## Code and evidence

- [Launcher](Ajar/Launcher.swift) and [build settings](Ajar/Ajar.mk) wrap the existing [session](ShareProbe.swift). The original Make targets and wire names remain available.
- [Region control](VMRegion.swift), [Metal crop](MetalCrop.swift), [viewer](PortalViewer.swift) and [VM transport](VMTransport.swift) implement the live path.
- [Investigation and test recipes](Investigation.md) preserve earlier results. Links into ignored logs and builds refer to local evidence. The [icon studies](Design/LogoConcepts/index.html) include the chosen Overlap artwork.

Known limits include slow first frames on some VMs, app-specific text selection, and restrictions on covered windows and inactive Spaces. The test suite cannot establish native interaction or latency on a real desktop.
