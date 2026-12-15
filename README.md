# Windows Upgrade All

The Windows counterpart of Mac Upgrade All: one command that updates
everything it can find on FREEHPGAMER, and honestly lists what it
cannot force. Built Dec 15, 2026, after Andrew asked for the same
thing on Windows — especially WSL, which otherwise only updates when
someone remembers to do it by hand.

## Run it

From the Mac: double-click **Windows Updater** in MyApps. It SSHes to
FREEHPGAMER over Tailscale (key auth, no password prompt) and streams
the run into the Terminal window; Enter closes the tab when done.

On the PC itself:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\AI\windows-upgrade-all\upgrade-all.ps1
```

Flags: `-Check` (report only), `-Yes` (no prompts), `-WindowsUpdate`
(also install Windows updates), `-IncludePinned`, `-NoWinget`,
`-NoWsl`, `-NoExtras`, `-Help`.

## What it does (dynamic scan, every run)

Nothing is hardcoded — each run re-scans, so installing/uninstalling
software just rolls with it:

1. **Inventory** — registry uninstall entries, diffed against last
   run; new installs and uninstalls are named.
2. **winget** — `upgrade --all --include-unknown`. Pinned packages are
   listed and respected unless `-IncludePinned`.
3. **WSL** — `wsl --update`, then package upgrades inside every distro
   (apt/dnf/pacman/apk auto-detected, run as root so no sudo prompt;
   docker-desktop distros skipped; distros that were stopped are
   stopped again after). **Homebrew inside a distro** is auto-detected
   every run (PATH, `/home/linuxbrew/.linuxbrew`, or `~/.linuxbrew`)
   and updated as the distro's default user — brew refuses root —
   with `brew update` + `brew upgrade` + `brew cleanup`; `-Check`
   reports outdated formulae. Homebrew 7.0.21 was installed in the
   Debian distro on Dec 15, 2026, and the updater found and updated
   it the same day.
4. **Extra managers, only if installed** — Chocolatey, Scoop, npm
   global, uv tools, .NET global tools, cargo (needs cargo-update).
   pip outdated packages are reported; only pip itself is upgraded,
   because bulk-upgrading a Python env can break dependent apps.
   uv tool environments get a junction-home repair first: uv points
   a tool's `pyvenv.cfg` home through its managed-Python minor-version
   junction, which Windows refuses to traverse from an elevated
   process ("untrusted mount point", os error 448) — and OpenSSH
   sessions for an admin account are elevated, so the tool looked
   vanished (`environment not found`, seen live Dec 15, 2026 with
   open-interpreter). A real run repoints home at the junction's
   real target directory (backup kept beside the cfg); `-Check`
   reports it without changing anything.
5. **Windows Update** — pending updates always listed; installing
   needs `-WindowsUpdate` or a yes at the prompt. `-Yes` alone never
   installs them, and the script never reboots — a pending reboot is
   reported at the end.

A failing step never aborts the rest. Per-step `[ OK ]` / `[FAIL]` /
`[SKIP]`, summary table, transcript log in
`%LOCALAPPDATA%\windows-upgrade-all\logs\`.

## Honest limits

- Over SSH (the Mac launcher), installers that demand an interactive
  UAC prompt can fail. Those surface as a winget `[FAIL]` with the
  exit code; rerun from the desktop for those. Everything else still
  updated.
- `-Check` starts WSL distros briefly to count pending packages
  (per the distro's last package-list update), then stops them again
  if they were stopped before. No packages change in check mode.

## Files

- `upgrade-all.ps1` — the updater (lives on the PC at
  `C:\AI\windows-upgrade-all\`)
- `Windows Updater.command` — Mac MyApps launcher (source copy; the
  live one is in `~/Applications/MyApps Folders/MyApps/` with a
  Windows-logo icon — edit it in place, never replace it, or the icon
  strips)
- `VERSION` — version tracker (1.1.3; 1.1.0 added WSL Homebrew
  detection/update, 1.1.1 fixed its detection quoting, 1.1.2 fixed
  launcher blank-spacing from stacked clear-screens, 1.1.3 translates
  conhost absolute cursor moves to newlines in the launcher — they
  interleaved the header into the output — and repairs uv tool
  junction homes)
