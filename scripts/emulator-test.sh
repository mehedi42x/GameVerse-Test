#!/usr/bin/env bash
# Emulator smoke test: install native APK, wait out the splash, tap
# "Play as guest" (coordinates taken from the uiautomator dump, never
# hardcoded), navigate Home, open FarmVerse, tap Play, wait for the
# package download, screenshot the running game, and fail on crash.
#
# No credentials are embedded. Play requires a signed-in account in
# the app (guest Play opens the auth screen), so when the auth gate
# appears and GV_TEST_EMAIL / GV_TEST_PASSWORD are present (GitHub
# Actions secrets only), the script logs in there and taps Play
# again. Without them it fails with that reason instead of passing
# on the welcome screen.
set -u
PKG="com.gameverse.app.kotlin"
OUT="emulator-artifacts"
APK="${1:-GameVerse-native-debug.apk}"
MODE="${GV_TEST_MODE:-guest}"
GAME_TITLE="${GV_TEST_GAME_TITLE:-FarmVerse}"
mkdir -p "$OUT"

shot() { adb exec-out screencap -p > "$OUT/$1.png" || true; }
dump_ui() {
  adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1
  adb pull /sdcard/ui.xml "$OUT/$1.xml" >/dev/null 2>&1 || true
}

# Print "x y" centre of a UI node from dump $2 whose text/content-desc
# matches $1. Mode $3: exact (default) | contains | smallest
# (smallest-area contains match — e.g. the FarmVerse card title, not
# the big hero title, which is not clickable).
# NOTE: parse the XML properly. The previous regex version read the
# wrong capture groups (x from the y coordinates, y from a group that
# does not exist), so it never produced coordinates and no tap ever
# happened — the app sat on the welcome screen and still "passed".
find_text_xy() {
  python3 - "$OUT/$2.xml" "$1" "${3:-exact}" <<'PY'
import re, sys
import xml.etree.ElementTree as ET
path, needle, mode = sys.argv[1], sys.argv[2].lower(), sys.argv[3]
try:
    root = ET.parse(path).getroot()
except Exception:
    sys.exit(1)
best = None
for node in root.iter("node"):
    label = (node.get("text") or node.get("content-desc") or "").strip()
    if not label:
        continue
    low = label.lower()
    if mode == "exact":
        if low != needle:
            continue
    elif needle not in low:
        continue
    m = re.match(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", node.get("bounds") or "")
    if not m:
        continue
    x1, y1, x2, y2 = (int(v) for v in m.groups())
    if x2 <= x1 or y2 <= y1:
        continue
    area = (x2 - x1) * (y2 - y1)
    cand = (area, (x1 + x2) // 2, (y1 + y2) // 2)
    if mode == "smallest":
        if best is None or cand[0] < best[0]:
            best = cand
    else:
        best = cand
        break
if best is None:
    sys.exit(1)
print(best[1], best[2])
PY
}

has_text() { find_text_xy "$1" "$2" "${3:-contains}" >/dev/null 2>&1; }

tap_text() { # text dump [mode]
  local xy
  xy="$(find_text_xy "$1" "$2" "${3:-exact}")" || {
    echo "Text '$1' not found in $2"
    return 1
  }
  echo "Tapping '$1' at $xy"
  # shellcheck disable=SC2086
  adb shell input tap $xy
}

# Poll the UI dump until text appears (splash/download/network waits
# are condition-based, not fixed sleeps). $1 text, $2 dump name,
# $3 timeout seconds, $4 mode.
wait_for_text() {
  local deadline=$((SECONDS + ${3:-30}))
  while [ "$SECONDS" -lt "$deadline" ]; do
    dump_ui "$2"
    if has_text "$1" "$2" "${4:-contains}"; then
      echo "Saw '$1'"
      return 0
    fi
    sleep 2
  done
  echo "Timed out waiting for '$1'"
  return 1
}

foreground_activity() {
  adb shell dumpsys activity activities 2>/dev/null \
    | grep -E "topResumedActivity|mResumedActivity" | head -1
}

# Escape a value for `adb shell input text` (device shell + %s space).
adb_text_escape() {
  python3 -c 'import sys; s=sys.argv[1].replace("%","%%").replace(" ","%s")
print("\x27"+s.replace("\x27","\x27\\\x27\x27")+"\x27")' "$1"
}

# Fill the auth screen from secrets and submit. Assumes auth is shown.
do_login() {
  dump_ui 05-auth; shot 05-auth
  tap_text "you@example.com" 05-auth || tap_text "Email" 05-auth || return 1
  sleep 1
  adb shell input text "$(adb_text_escape "$GV_TEST_EMAIL")"
  sleep 1
  dump_ui 05-auth-email
  tap_text "Your password" 05-auth-email || tap_text "Password" 05-auth-email || return 1
  sleep 1
  adb shell input text "$(adb_text_escape "$GV_TEST_PASSWORD")"
  sleep 1
  adb shell input keyevent 111 # hide keyboard so the button is visible
  sleep 1
  dump_ui 05-auth-filled; shot 05-auth-filled
  tap_text "Log in" 05-auth-filled || return 1
  # Auth closes on success (back to detail/home); it stays on failure.
  local deadline=$((SECONDS + 30))
  while [ "$SECONDS" -lt "$deadline" ]; do
    dump_ui 05-after-login
    if ! has_text "Authenticator code" 05-after-login; then
      echo "Login succeeded (auth screen closed)"
      return 0
    fi
    sleep 2
  done
  echo "Login did not complete (still on auth screen)"
  shot 05-login-failed
  return 1
}

# Library mode for offline unit-testing the helpers above.
if [ "${GV_EMU_TEST_LIB:-}" = "1" ]; then
  return 0 2>/dev/null || exit 0
fi

FAIL=0
fail() { echo "FAIL: $1"; FAIL=1; }

adb wait-for-device
adb shell getprop ro.build.version.sdk | tee "$OUT/sdk.txt"
adb logcat -c || true

echo "Installing $APK"
adb install -r "$APK" | tee "$OUT/install.txt"
grep -q Success "$OUT/install.txt" || fail "APK install failed"
# Deterministic start: signed out, no cached game package, so the
# splash -> welcome -> guest -> download path is really exercised.
adb shell pm clear "$PKG" >/dev/null || true
adb logcat -c || true

echo "Launching MainActivity"
adb shell am start -n "$PKG/com.gameverse.app.MainActivity" | tee "$OUT/launch.txt"
sleep 2; shot 00-splash; dump_ui 00-splash

# Splash has a 4s minimum; wait for the welcome screen (or Home if a
# session somehow survived) instead of guessing with a fixed sleep.
if wait_for_text "Play as guest" 01-welcome 45 exact; then
  shot 01-welcome
  if [ "$MODE" = "login" ] && [ -n "${GV_TEST_EMAIL:-}" ] && [ -n "${GV_TEST_PASSWORD:-}" ]; then
    echo "Login mode: using secrets (values never printed)"
    tap_text "Login" 01-welcome || fail "Login button not tappable"
    wait_for_text "Log in" 05-auth 20 exact || fail "auth screen did not appear"
    do_login || fail "login failed"
  else
    echo "Guest mode"
    tap_text "Play as guest" 01-welcome exact || fail "'Play as guest' not tappable"
  fi
elif has_text "Trending Games" 01-welcome; then
  echo "Already on Home (no welcome screen)"
else
  shot 01-welcome
  fail "welcome screen never appeared after splash"
fi

# Home: games load from the network, so wait for the list.
if [ "$FAIL" = 0 ]; then
  wait_for_text "Trending Games" 02-home 45 || fail "Home did not load"
  shot 02-home; dump_ui 02-home
fi

# Open FarmVerse. The card title (smallest match) is clickable; the
# hero title is not. Swipe the trending rail / page if it is off
# screen, then fall back to the Discover grid.
open_game_detail() {
  local attempt
  for attempt in 1 2 3 4; do
    dump_ui 03-home-search
    if has_text "$GAME_TITLE" 03-home-search contains; then
      tap_text "$GAME_TITLE" 03-home-search smallest && return 0
    fi
    # Swipe left on the trending rail, then scroll the page down.
    adb shell input swipe 900 1500 200 1500 300
    sleep 1
    adb shell input swipe 540 1800 540 900 300
    sleep 1
  done
  echo "Not found on Home, trying Discover"
  dump_ui 03-home-search
  tap_text "Discover" 03-home-search exact || return 1
  sleep 2
  for attempt in 1 2 3 4; do
    dump_ui 03-discover
    if has_text "$GAME_TITLE" 03-discover contains; then
      tap_text "$GAME_TITLE" 03-discover smallest && return 0
    fi
    adb shell input swipe 540 1800 540 900 300
    sleep 1
  done
  return 1
}

if [ "$FAIL" = 0 ]; then
  # Give the game list time to arrive before searching for the card.
  wait_for_text "$GAME_TITLE" 03-home-search 60 || true
  if open_game_detail; then
    if wait_for_text "Screenshots" 04-detail 30; then
      shot 04-detail; dump_ui 04-detail
    else
      shot 04-detail
      fail "game detail screen did not open"
    fi
  else
    shot 03-not-found
    fail "$GAME_TITLE card not found on Home/Discover"
  fi
fi

# Tap Play (exact button label — not "Play with Friend"/"Play Now"),
# then wait through auth gate (if any) + Resource loading download
# until GameActivity is foreground.
tap_play() {
  local attempt
  for attempt in 1 2 3; do
    dump_ui 04-detail
    if tap_text "▶ Play" 04-detail exact \
      || tap_text "▶ Update & Play" 04-detail exact; then
      return 0
    fi
    # Play button below the fold on shorter screens: scroll and retry.
    adb shell input swipe 540 1800 540 900 300
    sleep 1
  done
  return 1
}

if [ "$FAIL" = 0 ]; then
  tap_play || fail "Play button not tappable"
fi

if [ "$FAIL" = 0 ]; then
  echo "Waiting for download + GameActivity (up to 180s)"
  deadline=$((SECONDS + 180))
  logged_in=0
  game_started=0
  while [ "$SECONDS" -lt "$deadline" ]; do
    if foreground_activity | grep -q "GameActivity"; then
      game_started=1
      echo "GameActivity is foreground"
      break
    fi
    dump_ui 06-waiting
    if has_text "Resource loading" 06-waiting; then
      echo "Resource loading…"
    elif has_text "Authenticator code" 06-waiting; then
      # Guest Play opens auth: log in with secrets if provided.
      if [ -n "${GV_TEST_EMAIL:-}" ] && [ -n "${GV_TEST_PASSWORD:-}" ] && [ "$logged_in" = 0 ]; then
        echo "Auth gate: logging in with secrets, then Play again"
        if do_login; then
          logged_in=1
          wait_for_text "Screenshots" 04-detail 30 || true
          shot 04-detail-after-login
          tap_play || fail "Play button not tappable after login"
        else
          fail "login at auth gate failed"
          break
        fi
      else
        fail "Play requires login but GV_TEST_EMAIL/GV_TEST_PASSWORD secrets are not set"
        shot 06-auth-gate
        break
      fi
    fi
    sleep 3
  done
  [ "$game_started" = 1 ] || fail "GameActivity never became foreground (download/launch did not complete)"
fi

if [ "$FAIL" = 0 ]; then
  # Let the first frames render, then screenshot the actual game.
  sleep 10
  shot 07-game; dump_ui 07-game
  foreground_activity | tee "$OUT/foreground.txt"
  grep -q "GameActivity" "$OUT/foreground.txt" \
    || fail "GameActivity not foreground at screenshot time"
fi

adb shell pidof "$PKG" | tee "$OUT/pid.txt" || true
adb logcat -d > "$OUT/logcat.txt" || true
adb shell dumpsys package "$PKG" > "$OUT/package.txt" || true

if ! adb shell pidof "$PKG" >/dev/null 2>&1; then
  fail "app process not running"
fi
if grep -E "FATAL EXCEPTION|signal 11|CRASH:" "$OUT/logcat.txt" >/dev/null; then
  echo "Crash found in logcat:"
  grep -E "FATAL EXCEPTION|signal 11|CRASH:" "$OUT/logcat.txt" | head -20
  fail "crash found in logcat"
fi

[ "$FAIL" = 0 ] && echo "PASS: guest -> Home -> $GAME_TITLE -> Play -> download -> game running, no crash"
exit "$FAIL"
