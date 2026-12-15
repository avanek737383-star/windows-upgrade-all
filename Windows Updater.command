#!/bin/bash
# Windows Updater.command — MyApps launcher for Windows Upgrade All.
# SSHes from this Mac to FREEHPGAMER (Tailscale) and runs the Windows
# updater there, streaming its output into this Terminal window.
# The Terminal window IS the app: summary shows, Enter closes its own
# tab. Ctrl+C stops the run and closes the tab too (classic pattern).
# Extra args pass through, e.g. "Windows Updater.command -Check".
clear
WIN_HOST="Owner@100.64.20.50"   # FREEHPGAMER on Tailscale
MY_TTY="$(tty 2>/dev/null)"

close_this_tab() {
  if [ -z "$MY_TTY" ] || [ "$MY_TTY" = "not a tty" ]; then return 0; fi
  ( trap '' HUP; sleep 1; osascript - "$MY_TTY" >/dev/null 2>&1 <<'APPLESCRIPT'
on run argv
  set targetTTY to item 1 of argv
  tell application "Terminal"
    repeat with w in windows
      set tabList to tabs of w
      repeat with t in tabList
        try
          if tty of t is targetTTY then
            if (count of tabList) is 1 then
              close w
            else
              close t
            end if
            return
          end if
        end try
      end repeat
    end repeat
  end tell
end run
APPLESCRIPT
  ) &
}
trap 'echo ""; echo "🛑 Windows Updater stopped."; close_this_tab; exit 130' INT

echo "🪟 Windows Updater — connecting to FREEHPGAMER over Tailscale..."
echo "   (If the PC is asleep/offline this will time out in ~10s.)"
echo ""
ssh -t -o ConnectTimeout=10 "$WIN_HOST" \
  "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\AI\\windows-upgrade-all\\upgrade-all.ps1 $*"
RC=$?
echo ""
if [ $RC -eq 255 ]; then
  echo "⚠️  Could not reach FREEHPGAMER over SSH (asleep, offline, or Tailscale down)."
fi
read -r -p "Press Enter to close... "
close_this_tab
exit $RC
