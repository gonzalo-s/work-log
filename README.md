# Work Log

A Windows desktop tool for logging what you work on without breaking your
flow. Select any text (like a Jira ticket URL or a task description) in
any application, press a global shortcut, and it's saved under today's
date — no need to switch to this app, no need to interrupt what you're
doing. Work Log runs quietly from the system tray and stays out of your
taskbar.

![Work Log screenshot](docs/screenshot.png)

## Download

[**Download work-log.exe**](https://github.com/gonzalo-s/work-log/releases/latest/download/work-log.exe)
— a single portable file, no installer needed. Save it anywhere and run
it; there's nothing else to unpack alongside it.

See [Releases](https://github.com/gonzalo-s/work-log/releases) for
release notes and older versions.

## Why

Logging what you worked on (which ticket, which task, when) is only
useful if it's frictionless. If logging requires switching windows,
finding the app, and typing something out, it stops happening the moment
you're focused on something else. Work Log's entire interaction is:
select text, press a shortcut. That's it — the entry is captured and
timestamped without ever taking focus away from what you were doing.

## How it works

1. Select some text anywhere on your desktop — a Jira ticket ID, a Slack
   message, a line from your terminal, anything.
2. Press the global shortcut (**Ctrl+Alt+L** by default, changeable in
   Settings).
3. Work Log copies the selection and stores it under today's date. A
   brief toast confirms what was saved.
4. Open the app any time (from the tray icon) to browse entries by
   month, week, or day, or to see analytics on time spent per ticket,
   inferred from the gaps between consecutive entries.

The app itself has no window in the taskbar — it lives entirely in the
system tray. Closing its window just hides it; your data and the global
shortcut keep working in the background. Right-click (or left-click) the
tray icon for **Show Window** and **Exit**.

## Features

- **Global hotkey capture** — a configurable shortcut (Ctrl+Alt+L by
  default) stores the current text selection under today's date from
  anywhere on the desktop.
- **Month / Week / Day views** — browse logged entries with real calendar
  navigation; delete entries inline.
- **Copy and open entries** — copy a single entry's full text (e.g. the
  complete URL) with its copy icon, or a whole day with **Copy all**.
  Entries that are a link open in your default browser when clicked.
- **Clipboard-friendly capture** — after the shortcut captures your
  selection, whatever text you had on the clipboard before is put back.
- **Analytics** — time spent per ticket, inferred from gaps between
  consecutive entries, with configurable working hours and a fill-gaps
  option for the last entry of the day.
- **Settings** — working hours, light/dark/auto theme, global shortcut,
  fill-gaps behavior, and **Start with Windows** (launches minimized to
  the tray at sign-in, via the per-user `Run` registry key; no admin
  rights needed).
- **CSV export** — back up all entries via the native Save dialog.
- **System tray** — hidden from the taskbar; lives in the tray with an
  icon that adapts to Windows light/dark theme. Closing the window hides
  it to the tray instead of quitting; use the tray menu's Show Window /
  Exit to bring it back or quit for real. Only one instance runs at a
  time; launching it again brings the existing window forward.
- **About panel** — in-app explanation of how the app works.

## Data storage

Entries are stored as tab-separated `date\ttimestamp\ttext` lines in
`%APPDATA%\work-log\data.csv`. Settings live alongside in `settings.txt`.
Your entries are never sent anywhere — everything stays on your machine.

## Update checks

About 30 seconds after launch and then once a day, Work Log asks the
public GitHub Releases API whether a newer version exists. If one does,
a banner and a notification offer to open the release page; **nothing is
downloaded or installed automatically**. The request carries only a
generic `WorkLog-UpdateCheck` user agent — no entries, settings, or
user/machine details. Turn it off under Settings → *Check for updates
automatically*, or use *Check now* for a one-off check. Requests go
through WinHTTP, so the Windows proxy settings and certificate store are
respected.

## Building from source

Built on the [Native SDK](https://native-sdk.dev) using its WebView-shell
architecture: the UI is generated HTML/CSS/JS served from an embedded
WebView, with all app logic in Zig (`src/main.zig`).

```sh
native dev     # build and run the app with hot reload
native test    # run the app's test suite
native build   # produce a portable ReleaseFast binary in zig-out/bin/
native check   # validate app.zon
```

`native build` alone produces `zig-out/bin/work-log.exe` as a single,
fully portable file — copy it anywhere and run it directly. WebView2Loader.dll
and the tray icons are embedded in the exe and self-extracted to
`%APPDATA%\work-log\` (next to the data file) the first time it runs, so
no companion `assets/` folder or DLL needs to travel with it. There is
currently no installer.

(`native package-windows` still works and produces a folder-based
artifact, but it's no longer necessary for distributing this app.)

## Releasing

The update check compares the running version with the latest GitHub
release's tag, so for every release:

1. Bump the version in **both** `app.zon` (`.version`) and `src/main.zig`
   (`app_version`).
2. Build with `native build` and test the exe.
3. Publish a GitHub release tagged `vX.Y.Z` (e.g. `v0.4.0`) with
   `work-log.exe` attached. Pre-releases and drafts are ignored by the
   check.
