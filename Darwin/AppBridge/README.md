# App bridge

`wawona-app` shows an unmodified macOS application in the current Wayland
session. Each of its windows becomes an ordinary toplevel that the compositor
tiles, focuses, resizes and closes. Sheets and panels become dialogs. Menus and
popovers become popups.

```sh
wawona-app com.apple.systempreferences
wawona-app /System/Applications/TextEdit.app ~/notes.txt
wawona-app --pid 1234
wawona-app --all
wawona-app --session -- sway
```

It needs macOS's Accessibility and Screen Recording permissions. Errors are
JSON lines on stderr with an `error` message.

## How it works

`--all` adopts every application that opens a window, whatever started it. Run
one for a whole desktop.

`--session` runs a command, usually a compositor, and answers for the
permissions of everything in it. Use it where no application would, such as in a
login service. Bridges inside start their own copy of an application that is
already running, and quit it after its last window closes.

One process serves one application, so the compositor sees a separate client
with its own app ID.

- **Pixels** (`Capture.m`) come from WindowServer as IOSurfaces, one stream per
  window, only when the window changes. ScreenCaptureKit is the fallback.
- **Input** (`MacWindow.m`, `Focus.m`) is posted to the application's process
  and addressed to one window. The pointer, the keyboard focus and the window
  order of the macOS session stay as they are.
- **Geometry** goes through Accessibility. The application may refuse or clamp
  a size, and the surface follows what it really did.
- **Helpers** such as the save panel draw from another process. Their hidden
  window receives the input for the part they cover.
- **The stage** (`Stage.m`) is a virtual display, shared by all bridges, that
  holds the real windows out of sight. It goes away with the last bridge and
  macOS moves the windows back.
- **The menu bar** (`Menu.m`) is served as data on
  `$XDG_RUNTIME_DIR/menu-PID.sock`, one JSON object per line. Send
  `{"op":"menu"}` for the bar, `{"op":"menu","id":N}` for a submenu and
  `{"op":"press","id":N}` to choose an item. `{"changed":true}` announces that
  the menus are out of date.

## Clipboard

`wawona-app --clipboard` keeps the macOS pasteboard and the compositor's
clipboard the same through `ext-data-control-v1`. Run one per session. It
carries text, HTML, RTF, images, PDF and files, keeps the last copy available
after its source quits, and passes on the marks that password managers set.

## Private interfaces

Accessibility and ScreenCaptureKit are public. These are not, and each is looked
up at run time:

| Interface | Used for | Without it |
| --- | --- | --- |
| `SLSHWCaptureStreamCreateWithWindow` | Window streams | ScreenCaptureKit, which adds its own controls to title bars |
| `SLPSPostEventRecordTo` | Focus without raising | Inactive title bars, no key focus |
| `CGEventSetWindowLocation` | Clicks in windows out of sight | Clicks can miss |
| `CGVirtualDisplay` | The stage | Real windows stay on the main display |
| `SLSWindowIteratorGetParentID` | Parents of sheets | The window last used is the parent |
