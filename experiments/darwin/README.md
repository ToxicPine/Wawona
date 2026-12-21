# Native nested wlroots experiment

This directory is a standalone Nix package set for a Wayland client running
on Darwin. Pass the caller's pinned nixpkgs as `pkgs` to `default.nix`.
The tested versions are Wayland 1.25, wlroots 0.20.3 and grim 1.5.
Use a regular windowed Wawona instance. No root access, kernel DRM devices,
desktop takeover or SIP changes are needed.

The wlroots build uses the Wayland or headless backend with Pixman and
shared memory. The Wayland patch uses kqueue via epoll-shim, retrieves the
peer PID with LOCAL_PEERPID and sets close-on-exec on received descriptors.
The host can offer Linux buffer protocols. This build deliberately skips
binding them. The unconditionally linked libdrm entry points report no
devices or unsupported operations. The keyboard map uses a temporary unlinked
file because Darwin's POSIX shared memory does not implement fchmod.

For a compositor using this package set, export WLR_BACKENDS=wayland and
WLR_RENDERER=pixman. Set WAYLAND_DISPLAY to the absolute host socket and
give the child its own private XDG_RUNTIME_DIR. Connect applications and
grim to the child socket. The native headers include a small mouse button
name table for Sway. No physical input devices are opened.

This experiment is independent of the main application build. It does not
enable GPU rendering, Xwayland, direct device access or app capture.

## AppKit client

Build the package set's `appkit` attribute, then run `wayland-appkit` on the
child display. This is a native macOS process. Its offscreen NSWindow owns
an NSTextView and NSButton. AppKit draws into shared memory and Wayland
delivers keys, clicks and size changes. Text is temporary. The demo maps a
subset of events, with no clipboard, IME, scrolling or full responder chain.
It needs a logged-in Mac GUI session and no screen recording permission.

On macOS 14 or newer, `wayland-appkit --list` lists shareable windows and
`wayland-appkit --window ID` previews one selected window via ScreenCaptureKit.
This separate, read-only mode requires existing Screen Recording permission.
It never requests a whole display or forwards input. The source app still
belongs to WindowServer. Close the preview to stop capture.

## GTK layer surfaces

The `gtk` and `layer` attributes build GTK 3.24 and gtk-layer-shell with
Wayland on Darwin, including their GObject introspection data. Use them
together, with GDK_BACKEND=wayland and GDK_GL=disable. This is a Cairo
path. The EGL headers let GTK compile, with no EGL driver provided. Do
not load the stock Quartz GDK or its typelibs into the same process.

## Interactive System Settings experiment

On macOS 14 or later, run `wayland-appkit --settings` from a **trusted**
Wayland session. It requires an unlocked desktop, Screen Recording and
Accessibility for the launching app. Check grants with
`wayland-appkit --permissions`. The separate, explicit
`wayland-appkit --request-permissions` command asks macOS for missing
grants. Neither command captures a window or sends input. After approval,
rerun `--permissions` from the same environment. The `--settings` command
exits if access is missing. Only the Apple System
Settings bundle at its system path is opened. The ordinary `--window ID`
path remains view-only.

This is an independent prototype of the same per-window approach described
by [Wawona Swinging Bridge](https://wawona.io/docs/user/swinging-bridge/).
ScreenCaptureKit supplies one window, rendered aspect-fit in an xdg toplevel.
The focused surface maps clicks, drags, scroll, text and navigation keys
back to the original process. This gives that Wayland session access to
the live Settings UI. Do not expose it to untrusted clients. Input is
PID-targeted, so a sheet within the same app could receive it. The helper
does not post events system-wide. It ignores clicks in the letterbox area.
Closing the tile stops the bridge and leaves the original application open.

The original stays in WindowServer. Tile resizes scale the image. No native
window resize, multi-window routing, secure input, global shortcuts or
clipboard integration. The geometry tests run at build time. Live interaction
requires an authorized Mac and remains experimental.
