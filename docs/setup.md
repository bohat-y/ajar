# Run Ajar

Use an Apple silicon Mac with Xcode, the Metal compiler and an Apple Development identity. Both desktops need macOS 14.2 or later and Metal.

```sh
make ajar-sign
open build/Ajar.app
```

1. In UTM, use shared networking with host `192.168.64.1`. Share a dedicated writable `VMShare` folder with your trusted guest.
2. Copy `build/Ajar-VM.zip` into that folder. Inside the VM, copy the ZIP to the Desktop before expanding it. Open Ajar.
3. On the host, choose **Host on this Mac** and select the folder. In the VM, choose **Join from VM** and open the matching invitation within three minutes. Keep it private.
4. Grant Screen Recording on each Mac. Accessibility is optional for control. Keep the same signed copy and location for updates.

Draw on one display per side. Press **P** for a pointer or **C** for supported actions in Safari and TextEdit. Try **+10°** and drag to select a word. **Esc** cancels selection. **Stop** or **⌘Q** ends the session.

**L shares pixels immediately** as you draw. Press it again to stop the preview. Excluding Ajar and UTM can reveal windows behind them. Guest logs beside the invitation can include app names and window geometry.
