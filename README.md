# Bazuca Mouse

Sets up the buttons and wheels of a Logitech MX Master mouse from the menu bar: a small, free alternative to
Logi Options+.

![The Bazuca Mouse settings: what each button and wheel of the MX Master does](screenshots/01-button-settings.webp)

## Features

- A drawing of your mouse in the settings: click a control on it (or press it on the mouse) and pick its action.
- Actions for the middle, back, forward, gesture and mode shift buttons, and both directions of the thumb wheel:
  switch desktops, Mission Control, media and volume, brightness, Spotlight, screenshots, lock screen, dictation,
  sleep, copy and paste, open an app, or any keyboard shortcut.
- **Gestures**: hold a button and drag up, down, left or right for four more actions.
- **More actions**: double click, hold, and hold + scroll wheel or thumb wheel.
- Reverse the thumb wheel's scrolling direction.
- Battery level in the settings window.
- Optional: the buttons keep working while a password field has the focus (see below).
- Optional: the buttons also work on a second Mac while Universal Control has the cursor there.
- Settings in `~/.config/mouse/config`; log in `~/Library/Logs/mouse.log`.

## Requirements

- macOS 12 or later, Apple silicon or Intel (one universal app).
- An MX Master 2S, 3, 3 for Mac, 3S or 4, connected over **Bluetooth**. Logitech's USB receivers (Unifying, Bolt)
  are not supported. Developed and tested with an MX Master 3; the other models should work but haven't been tried.
- Logi Options+ must not be running: both want to control the same buttons.

## Install

1. Download `Bazuca-Mouse.zip` from the [latest release](../../releases/latest) and unzip it.
2. Move **Bazuca Mouse.app** to **Applications** and open it.
3. macOS will say it can't verify the developer: Bazuca Soft apps are free and not notarized by Apple. Open
   **System Settings › Privacy & Security**, scroll down and click **Open Anyway** next to "Bazuca Mouse" (only the
   first time).
4. Allow it in **System Settings › Privacy & Security** under **Input Monitoring** (to read the buttons) and
   **Accessibility** (to send shortcuts).

The first time you open it, Bazuca Mouse also starts at every login. To stop that, turn it off in
**System Settings › General › Login Items**.

Because the app isn't signed with a paid Apple certificate, macOS asks for the permissions again after each update.

## Password fields

While a password field has the focus, macOS turns on Secure Input and cuts ordinary apps off from the mouse: the
actions you chose (switching desktops, shortcuts, gestures, thumb wheel actions…) do nothing until you leave the
field; only clicking, scrolling and moving the pointer keep working. To keep the actions working, tick **Keep the buttons working in password
fields** in the settings. macOS asks for an administrator password once; Bazuca Mouse then installs a copy of
itself that runs as root as a small helper (`/Library/PrivilegedHelperTools/com.bazucasoft.mouse.helper.app`, owned
by root so no other app can change it). It only passes the mouse's own reports to the app, never anything typed on
a keyboard. Untick it to remove the helper.

After an update, macOS no longer accepts the old copy: the settings then ask you to untick and tick it again.

## Use with another Mac (Universal Control)

1. Install Bazuca Mouse on both Macs.
2. On the other Mac (the one without the mouse), tick **Use with another Mac** and keep the window open.
3. On the Mac the mouse is connected to, tick **Use with another Mac** too and click **Pair** next to the other Mac.
4. Both Macs show the same 6-digit code: if it matches, click **Pair** on the other Mac.

Then the buttons do their actions on whichever Mac has the cursor. The Macs agree on a key that signs every
action (kept in `~/.config/mouse/remote-key`); the code makes sure nobody else on the network got in between.

## Build from source

Requires Xcode (the command line tools alone lack `actool`, used for the icon).

```sh
make            # builds and installs /Applications/Bazuca Mouse.app
```

Optional `local.mk` (ignored by git) for your own settings, for example `SIGN = Apple Development` to sign with
your certificate so the permissions survive rebuilds.

## License

MIT — see [LICENSE](LICENSE). © 2026 Francisco Pedroso (Bazuca Soft).

The mouse drawing is traced from a 3D model licensed under CC BY 4.0 — see [CREDITS](CREDITS). Logitech and
MX Master are trademarks of Logitech; Bazuca Mouse is not made or endorsed by Logitech.
