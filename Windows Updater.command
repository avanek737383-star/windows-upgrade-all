#!/bin/bash
# Windows Updater.command — MyApps launcher for Windows Upgrade All.
# Foreground-default edition (Dec 19, 2026): runs directly over SSH
# in this window (Ctrl+C stops it) UNLESS a Tailscale upgrade is
# pending (or -Detached given) - only then detached, since tailscaled
# restarting would kill the SSH session mid-run. A stale detached
# run (no output 15+ min, e.g. hung Voicemod installer Dec 18-19)
# prompts to kill/recover instead of being adopted forever.
# Soft-retry edition (Dec 18, 2026): the run itself is detached on
# FREEHPGAMER (run-detached.ps1, owned by WMI), and this window is
# just a viewer. It launches the run, waits for the Windows-side ack,
# then streams the run's output log by byte offset. If the connection
# drops mid-run — e.g. winget upgrades Tailscale and tailscaled
# restarts under us, which killed the old direct-SSH run after 1 of
# 12 upgrades — this reconnects and resumes streaming exactly where
# it left off. The run never notices. If the worker itself dies
# without a done-ack, it is relaunched once under the same run id.
# Ctrl+C stops watching (the run keeps going); reattach any time with
#   Windows Updater.command -Reattach <run-id>
# The Terminal window IS the app: summary shows, then the tab auto-closes
# after a 5s countdown (any key keeps it open).
# Extra args pass through: -Check -Yes -WindowsUpdate -IncludePinned
# -NoWinget -NoWsl -NoExtras.
# No `clear` here: Terminal.app turns a clear into a screenful of
# blank rows in the scrollback (Dec 15, 2026).
WIN_HOST="Owner@100.64.20.50"   # FREEHPGAMER on Tailscale
REMOTE_PS='powershell -NoProfile -ExecutionPolicy Bypass -File C:\AI\windows-upgrade-all\run-detached.ps1'
MY_TTY="$(tty 2>/dev/null)"

close_this_tab() {
  if [ -z "$MY_TTY" ] || [ "$MY_TTY" = "not a tty" ]; then return 0; fi
  ( trap '' HUP; sleep 1; osascript - "$MY_TTY" >>"$HOME/Library/Logs/myapps-autoclose.log" 2>&1 <<'APPLESCRIPT'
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
  ) >/dev/null 2>&1 &
  disown 2>/dev/null || true
}

# Auto-close (Andrew, Dec 21 2026): summary shows, then this tab closes
# itself after a short countdown — no Press Enter. Any key keeps the
# tab open as a normal shell. Only this tab (matched by tty) closes.
auto_close_countdown() {
  echo ""
  printf "Closing this tab in 5s — press any key to keep it open… "
  if read -t 5 -n 1 -s _key; then
    echo ""
    echo "Keeping this tab open. (Close it yourself when done.)"
    trap - INT
    exec "${SHELL:-/bin/zsh}" -i
  fi
  echo ""
  close_this_tab
}

# ------------------------------------------------------------ args
RUN_ID=""
REATTACH=0
PASS_ARGS=()
CHECK=0; YES=0; WINUPDATE=0; FORCE_DETACHED=0; FORCE_FG=0
while [ $# -gt 0 ]; do
  case "$1" in
    -Reattach) RUN_ID="$2"; REATTACH=1; shift 2 ;;
    -Check) CHECK=1; PASS_ARGS+=(-Check); shift ;;
    -Yes) YES=1; PASS_ARGS+=(-Yes); shift ;;
    -WindowsUpdate) WINUPDATE=1; PASS_ARGS+=(-WindowsUpdate); shift ;;
    -IncludePinned|-NoWinget|-NoWsl|-NoExtras) PASS_ARGS+=("$1"); shift ;;
    -Detached) FORCE_DETACHED=1; shift ;;
    -Foreground) FORCE_FG=1; shift ;;
    *) echo "Unknown argument: $1"; echo "Usage: Windows Updater.command [-Check] [-Yes] [-WindowsUpdate] [-IncludePinned] [-NoWinget] [-NoWsl] [-NoExtras] [-Reattach <run-id>]"
       auto_close_countdown; exit 2 ;;
  esac
done
if [ -z "$RUN_ID" ]; then
  RUN_ID="run-$(date +%Y%m%d-%H%M%S)-$$"
fi
case "$RUN_ID" in
  *[!A-Za-z0-9-]*|'') echo "Bad run id: $RUN_ID"; auto_close_countdown; exit 2 ;;
esac

trap 'echo ""; echo "👀 Stopped watching — the run continues detached on FREEHPGAMER."; echo "   Reattach: Windows Updater.command -Reattach '"$RUN_ID"'"; close_this_tab; exit 130' INT

echo "🪟 Windows Updater — connecting to FREEHPGAMER over Tailscale..."
echo "   (If the PC is asleep/offline this will time out in ~10s.)"
echo "   Run id: $RUN_ID"

# Windows Update is ask-first and never forced. The detached worker
# can't prompt, so ask here, before launch, unless -Check/-Yes or
# -WindowsUpdate already settled it.
if [ "$REATTACH" -eq 0 ] && [ "$CHECK" -eq 0 ] && [ "$YES" -eq 0 ] && [ "$WINUPDATE" -eq 0 ]; then
  read -r -p "Install pending Windows updates too, if any? May require a reboot afterwards [y/N] " ANSWER
  case "$ANSWER" in
    [yY]*) PASS_ARGS+=(-WindowsUpdate) ;;
  esac
fi

# The perl filter neutralizes conhost screen-control sequences (see
# Dec 15, 2026 notes): strip clear/home/title/win32-input modes and
# translate absolute cursor positioning to newlines. Detached output
# is a plain log with little of this, but winget can still emit some.
filter_output() {
  perl -e '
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
}

# ssh with a hard timeout so a half-open connection (the Dec 18
# spinner) fails fast instead of hanging: ServerAlive probes kill a
# dead session in ~15s.
remote() {
  ssh -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
      -o BatchMode=yes "$WIN_HOST" "$REMOTE_PS $*"
}

# ------------------------------------------------- foreground default
# Detached only when Tailscale itself will upgrade (SSH would die) or
# -Detached/-Reattach. Otherwise this window IS the run.
if [ "$REATTACH" -eq 0 ] && [ "$FORCE_DETACHED" -eq 0 ]; then
  USE_DETACHED=0
  if [ "$FORCE_FG" -eq 0 ] && [ "$CHECK" -eq 0 ]; then
    TS_PENDING="$(ssh -o ConnectTimeout=10 -o BatchMode=yes "$WIN_HOST" "powershell -NoProfile -Command \"winget upgrade --id Tailscale.Tailscale --accept-source-agreements 2>\$null | Select-String Tailscale\"" 2>/dev/null)"
    case "$TS_PENDING" in *Tailscale*) USE_DETACHED=1 ;; esac
  fi
  if [ "$USE_DETACHED" -eq 0 ]; then
    echo "🖥️  Foreground run over SSH (no Tailscale upgrade pending). Ctrl+C stops it."
    trap 'echo ""; echo "🛑 Stopped."; close_this_tab; exit 130' INT
    ssh $( [ -t 0 ] && echo -tt ) -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 "$WIN_HOST" "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\AI\\windows-upgrade-all\\upgrade-all.ps1 ${PASS_ARGS[*]}" 2>&1 | filter_output
    RC=${PIPESTATUS[0]}
    echo ""
    if [ "$RC" -eq 0 ]; then echo "🎉 Windows Updater finished."; else echo "⚠️  Windows Updater finished with exit $RC — see [FAIL] lines above."; fi
    auto_close_countdown
    exit "$RC"
  else
    echo "📡 Tailscale upgrade pending — using detached mode so tailscaled restarting can't kill the run."
  fi
fi

# ------------------------------------------------------------ launch
# Idempotent on the Windows side: retrying a launch whose ack was
# lost returns the existing run instead of starting a second one.
launch_run() {
  local attempt ack
  for attempt in 1 2 3 4 5 6; do
    ack="$(remote -Mode Launch -RunId "$RUN_ID" "${PASS_ARGS[@]}" 2>/dev/null)"
    case "$ack" in
      *"@@ACK state=running"*|*"@@ACK state=done"*)
        # Adopt the run id the PC acked (another run may already be
        # active; we watch that one rather than fight it).
        local acked
        acked="$(printf '%s' "$ack" | sed -n 's/.*runId=\([A-Za-z0-9-]*\).*/\1/p')"
        if [ -n "$acked" ] && [ "$acked" != "$RUN_ID" ]; then
          echo "ℹ️  Another run is already active on FREEHPGAMER — watching it instead: $acked"
          RUN_ID="$acked"
        fi
        echo "✅ Ack from FREEHPGAMER: run is detached and going."
        echo ""
        return 0 ;;
      *"@@ACK state=stale"*)
        local stale_id; stale_id="$(printf '%s' "$ack" | sed -n 's/.*runId=\([A-Za-z0-9-]*\).*/\1/p')"
        echo "⚠️  A previous detached run ($stale_id) is stale — alive but no output for 15+ min (hung installer?)."
        read -r -p "Kill that stale run and start fresh? [y/N] " RECOVER_ANSWER
        case "$RECOVER_ANSWER" in
          [yY]*)
            remote -Mode Recover -RunId "$stale_id" >/dev/null 2>&1
            echo "🧹 Stale run recovered/killed. Launching fresh..."
            RUN_ID="run-$(date +%Y%m%d-%H%M%S)-$$"
            ;;
          *) echo "Leaving the stale run alone; not starting a competing updater."; return 1 ;;
        esac
        ;;
      *"@@ACK state=launch-failed"*|*"@@ACK state=launch-timeout"*)
        echo "⚠️  FREEHPGAMER could not start the detached run: $ack"
        return 1 ;;
    esac
    echo "… no ack yet (attempt $attempt/6) — soft retry in 5s"
    sleep 5
  done
  echo "⚠️  Could not reach FREEHPGAMER over SSH (asleep, offline, or Tailscale down)."
  return 1
}

if [ "$REATTACH" -eq 0 ]; then
  if ! launch_run; then
    auto_close_countdown
    exit 255
  fi
else
  echo "👀 Reattaching to run $RUN_ID..."
  echo ""
fi

# ------------------------------------------------------------ stream
OFFSET=0
RELAUNCHES=0
LAST_OUTPUT=$(date +%s)
TMP_CHUNK="$(mktemp -t win-updater-chunk)"
trap 'rm -f "$TMP_CHUNK"' EXIT

while :; do
  if remote -Mode Poll -RunId "$RUN_ID" -Offset "$OFFSET" > "$TMP_CHUNK" 2>/dev/null; then
    HEADER="$(head -n 1 "$TMP_CHUNK")"
    case "$HEADER" in
      "@@ACK state="*)
        STATE="$(printf '%s' "$HEADER" | sed -n 's/.*state=\([a-z-]*\).*/\1/p')"
        NEW_OFFSET="$(printf '%s' "$HEADER" | sed -n 's/.*offset=\([0-9]*\).*/\1/p')"
        EXIT_CODE="$(printf '%s' "$HEADER" | sed -n 's/.*exit=\([0-9-]*\).*/\1/p')"
        # Everything after the header line is new log output.
        if [ -n "$NEW_OFFSET" ] && [ "$NEW_OFFSET" -gt "$OFFSET" ]; then
          tail -n +2 "$TMP_CHUNK" | filter_output
          OFFSET="$NEW_OFFSET"
          LAST_OUTPUT=$(date +%s)
        fi
        case "$STATE" in
          done)
            echo ""
            if [ "$EXIT_CODE" = "0" ] || [ "$EXIT_CODE" = "-" ]; then
              echo "🎉 Windows Updater finished (run $RUN_ID)."
              RC=0
            else
              echo "⚠️  Windows Updater finished with failures (exit $EXIT_CODE, run $RUN_ID) — see [FAIL] lines above."
              RC="$EXIT_CODE"
            fi
            break ;;
          crashed)
            if [ "$RELAUNCHES" -lt 1 ]; then
              RELAUNCHES=$((RELAUNCHES + 1))
              echo ""
              echo "⚠️  The detached run died without finishing — soft retry: relaunching it once (upgrades already done stay done)."
              OFFSET=0
              if ! launch_run; then RC=255; break; fi
            else
              echo ""
              echo "⚠️  The detached run died again without a done-ack. Not relaunching a third time — check the log on FREEHPGAMER under %LOCALAPPDATA%\\windows-upgrade-all\\runs\\$RUN_ID\\"
              RC=1
              break
            fi ;;
          missing)
            echo "⚠️  No run $RUN_ID on FREEHPGAMER (wrong id, or state was cleaned up)."
            RC=1
            break ;;
          running)
            NOW=$(date +%s)
            if [ $((NOW - LAST_OUTPUT)) -ge 30 ]; then
              echo "… still running on FREEHPGAMER (no new output for $((NOW - LAST_OUTPUT))s; detached, safe to close this window and reattach later)"
              LAST_OUTPUT=$NOW
            fi
            sleep 2 ;;
        esac
        ;;
      *)
        echo "… unexpected reply from FREEHPGAMER, soft retry in 5s"
        sleep 5 ;;
    esac
  else
    # Connection dropped mid-run. The run is detached, so this is
    # expected when Tailscale itself updates: wait, reconnect, and
    # resume streaming from OFFSET. Nothing is lost.
    echo ""
    echo "⚠️  Connection to FREEHPGAMER dropped — the run continues detached on the PC"
    echo "   (this is what a Tailscale update restarting tailscaled looks like)."
    echo "   Soft retry: reconnecting and resuming output where it left off…"
    sleep 5
    LAST_OUTPUT=$(date +%s)
  fi
done

auto_close_countdown
exit "${RC:-0}"
