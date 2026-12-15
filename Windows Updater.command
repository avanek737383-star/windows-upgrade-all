#!/bin/bash
# Windows Updater.command — MyApps launcher for Windows Upgrade All.
# SSHes from this Mac to FREEHPGAMER (Tailscale) and runs the Windows
# updater there, streaming its output into this Terminal window.
# The Terminal window IS the app: summary shows, Enter closes its own
# tab. Ctrl+C stops the run and closes the tab too (classic pattern).
# Extra args pass through, e.g. "Windows Updater.command -Check".
# No `clear` here: Terminal.app turns a clear into a screenful of
# blank rows in the scrollback, which showed up as weird spacing
# when Andrew copied a run's output (Dec 15, 2026).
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
# The perl filter neutralizes the screen-control sequences Windows'
# conhost emits over the SSH PTY. Left in, Terminal.app interprets
# them against its own screen and the copied/scrolled output comes
# out interleaved: the clear-screen/home at session start leaves a
# screenful of blank rows, and conhost's absolute cursor moves
# (ESC[row;1H, which it uses instead of blank lines before colored
# headings) overwrite earlier lines - Andrew's Dec 15, 2026 run had
# the "Windows Upgrade All" header and log path surface halfway
# down, merged into the WSL heading. So: strip clear/home/title/
# win32-input modes, and translate absolute cursor positioning to
# newlines (blank line + heading, as intended). Everything else -
# colors, winget progress bars, prompts - passes through untouched,
# chunk by chunk, so progress stays live. A trailing partial escape
# sequence is held back until the next chunk completes it.
ssh -t -o ConnectTimeout=10 "$WIN_HOST" \
  "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\AI\\windows-upgrade-all\\upgrade-all.ps1 $*" \
  | perl -e '
      $| = 1; binmode STDIN; binmode STDOUT;
      $buf = ""; $last = "\n";
      while (1) {
        $n = sysread(STDIN, $chunk, 8192);
        last if !defined $n or $n == 0;
        $buf .= $chunk;
        $hold = "";
        if ($buf =~ /(\x1b(?:\[[0-9;?]*|\][^\x07\x1b]*)?)$/) {
          $hold = $1;
          $buf = substr($buf, 0, length($buf) - length($hold));
        }
        $buf =~ s/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)//g;
        $buf =~ s/\x1b\[(?:2J|3J|H|1;1H)//g;
        $buf =~ s/\x1b\[\?(?:9001|1004)[hl]//g;
        # Absolute cursor position -> newline(s). Track the last
        # emitted character so a move right after a newline does not
        # stack up extra blank lines.
        $out = "";
        while ($buf =~ /\G(.*?)\x1b\[(\d+);(\d+)[Hf]/gcs) {
          $out .= $1;
          $prev = length($out) ? substr($out, -1) : $last;
          $out .= ($prev eq "\n") ? "\r\n" : "\r\n\r\n";
        }
        $buf =~ /\G(.*)\z/gcs;
        $out .= $1;
        print $out;
        $last = substr($out, -1) if length $out;
        $buf = $hold;
      }
      print $buf if length $buf;
    '
RC=${PIPESTATUS[0]}
echo ""
if [ $RC -eq 255 ]; then
  echo "⚠️  Could not reach FREEHPGAMER over SSH (asleep, offline, or Tailscale down)."
fi
read -r -p "Press Enter to close... "
close_this_tab
exit $RC
