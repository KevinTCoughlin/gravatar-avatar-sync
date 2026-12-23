#!/usr/bin/env bash
# Integration tests for gravatar-avatar-sync — CI-safe (no real network or D-Bus calls)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MAIN_SCRIPT="$REPO_ROOT/bin/gravatar-avatar-sync"

pass=0
fail=0

pass_test() { echo "PASS: $1"; (( pass++ )) || true; }
fail_test() { echo "FAIL: $1"; (( fail++ )) || true; }

assert_equals() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$actual" == "$expected" ]]; then
    pass_test "$desc"
  else
    echo "  expected: '$expected'"
    echo "  actual:   '$actual'"
    fail_test "$desc"
  fi
}

assert_nonzero() {
  local desc="$1" status="$2"
  if (( status != 0 )); then
    pass_test "$desc"
  else
    echo "  expected non-zero exit status, got: $status"
    fail_test "$desc"
  fi
}

assert_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass_test "$desc"
  else
    echo "  expected to contain: '$needle'"
    echo "  got: '$haystack'"
    fail_test "$desc"
  fi
}

# ---------------------------------------------------------------------------
# Shared setup: create a temp mock directory and a temp home directory
# ---------------------------------------------------------------------------

MOCK_DIR="$(mktemp -d)"
FAKE_HOME="$(mktemp -d)"
trap 'rm -rf "$MOCK_DIR" "$FAKE_HOME"' EXIT

# Helper: run the main script hermetically — mocked PATH, isolated HOME and
# XDG dirs, and a clean slate of GRAVATAR_* variables. Leading NAME=VALUE
# arguments are passed to the script's environment.
# Usage: run_script [NAME=VALUE ...] [script args...]
run_script() {
  local envs=()
  while [[ $# -gt 0 && "$1" == *=* ]]; do
    envs+=("$1")
    shift
  done
  env -u GRAVATAR_EMAIL -u GRAVATAR_USERNAME -u GRAVATAR_SIZE -u GRAVATAR_DEFAULT \
    -u GRAVATAR_PROVIDER \
    HOME="$FAKE_HOME" \
    XDG_CONFIG_HOME="$FAKE_HOME/.config" \
    XDG_DATA_HOME="$FAKE_HOME/.local/share" \
    PATH="$MOCK_DIR:$PATH" \
    "${envs[@]}" \
    bash "$MAIN_SCRIPT" "$@"
}

# ---------------------------------------------------------------------------
# Mock helper: write a simple executable to MOCK_DIR
# ---------------------------------------------------------------------------

install_mock() {
  local name="$1" body="$2"
  printf '#!/usr/bin/env bash\n%s\n' "$body" > "$MOCK_DIR/$name"
  chmod +x "$MOCK_DIR/$name"
}

# ---------------------------------------------------------------------------
# Scenario 1: no identity supplied → script exits with a clear error message
# ---------------------------------------------------------------------------

# Provide a curl stub so we don't hit the network; the script should exit
# before it ever calls curl, but have it available just in case.
install_mock curl 'echo "{}" ; exit 0'
install_mock gdbus 'exit 0'
install_mock file 'echo "image/jpeg"'

status=0
error_output="$(run_script 2>&1)" || status=$?

assert_contains "no identity: exits with helpful message" "No identity found" "$error_output"
assert_nonzero "no identity: exits non-zero" "$status"

# ---------------------------------------------------------------------------
# Scenario 2: email provided via GRAVATAR_EMAIL → builds correct Gravatar URL
# ---------------------------------------------------------------------------

# Mock curl: first call (avatar download) writes a fake JPEG
# shellcheck disable=SC2016
install_mock curl '
  # Capture all arguments
  args=("$@")
  for i in "${!args[@]}"; do
    if [[ "${args[$i]}" == "-o" ]]; then
      outfile="${args[$((i+1))]}"
      # Minimal JPEG magic bytes
      printf "\xff\xd8\xff\xe0" > "$outfile"
      exit 0
    fi
  done
  # Profile JSON fallback (not needed for email path)
  echo "{}"
'

install_mock file 'echo "image/jpeg"'

# Stub commands that the script will call at the end but we cannot use in CI
install_mock gdbus 'exit 0'

output="$(run_script GRAVATAR_EMAIL="test@example.com" GRAVATAR_SIZE="256" 2>&1)"

assert_contains "email path: success message shown"      "Updated avatar from Gravatar" "$output"
assert_contains "email path: source label in output"     "test@example.com"             "$output"
assert_contains "email path: size shown in output"       "size=256"                     "$output"

# Verify the avatar files were placed in the fake home
if [[ -f "$FAKE_HOME/.face" ]]; then
  pass_test "email path: ~/.face created"
else
  fail_test "email path: ~/.face created"
fi
if [[ -f "$FAKE_HOME/.face.icon" ]]; then
  pass_test "email path: ~/.face.icon created"
else
  fail_test "email path: ~/.face.icon created"
fi

# ---------------------------------------------------------------------------
# Scenario 3: username provided via GRAVATAR_USERNAME → uses profile JSON
# ---------------------------------------------------------------------------

# Reset fake home so previous avatar files don't interfere
rm -rf "$FAKE_HOME"
FAKE_HOME="$(mktemp -d)"

# Mock curl: returns a profile JSON containing a photo URL on the first call,
# then writes a fake image on the second call (avatar download).
CALL_COUNT_FILE="$(mktemp)"
printf '0' > "$CALL_COUNT_FILE"

install_mock curl "
  count=\$(cat '$CALL_COUNT_FILE')
  count=\$(( count + 1 ))
  printf '%s' \"\$count\" > '$CALL_COUNT_FILE'

  args=(\"\$@\")
  for i in \"\${!args[@]}\"; do
    if [[ \"\${args[\$i]}\" == \"-o\" ]]; then
      outfile=\"\${args[\$(( i + 1 ))]}\"
      printf '\xff\xd8\xff\xe0' > \"\$outfile\"
      exit 0
    fi
  done

  # Profile JSON call
  printf '%s' '{\"entry\":[{\"photos\":[{\"value\":\"https://example.com/photo.jpg\"}],\"thumbnailUrl\":\"https://example.com/photo.jpg\"}]}'
"

install_mock file 'echo "image/jpeg"'
install_mock gdbus 'exit 0'

output="$(run_script GRAVATAR_USERNAME="testuser" GRAVATAR_SIZE="128" 2>&1)"

assert_contains "username path: success message shown"  "Updated avatar from Gravatar" "$output"
assert_contains "username path: source label in output" "testuser"                     "$output"

rm -f "$CALL_COUNT_FILE"

# ---------------------------------------------------------------------------
# Scenario 4: unsupported MIME type → script exits with error
# ---------------------------------------------------------------------------

# shellcheck disable=SC2016
install_mock curl '
  args=("$@")
  for i in "${!args[@]}"; do
    if [[ "${args[$i]}" == "-o" ]]; then
      printf "not an image" > "${args[$((i+1))]}"
      exit 0
    fi
  done
  echo "{}"
'
install_mock file 'echo "text/plain"'
install_mock gdbus 'exit 0'

mime_status=0
mime_error="$(run_script GRAVATAR_EMAIL="test@example.com" GRAVATAR_SIZE="256" 2>&1)" || mime_status=$?

assert_contains "unsupported MIME type: exits with error" "Unsupported image type" "$mime_error"
assert_nonzero "unsupported MIME type: exits non-zero" "$mime_status"

# ---------------------------------------------------------------------------
# Scenario 4b: empty/whitespace higher-priority sources fall back cleanly
# ---------------------------------------------------------------------------

rm -rf "$FAKE_HOME"
FAKE_HOME="$(mktemp -d)"
mkdir -p "$FAKE_HOME/.config/gravatar-avatar-sync"
printf '   \n' > "$FAKE_HOME/.config/gravatar-avatar-sync/email"

# shellcheck disable=SC2016
install_mock curl '
  args=("$@")
  for i in "${!args[@]}"; do
    if [[ "${args[$i]}" == "-o" ]]; then
      printf "\xff\xd8\xff\xe0" > "${args[$((i+1))]}"
      exit 0
    fi
  done
  printf "%s" "{\"entry\":[{\"photos\":[{\"value\":\"https://example.com/photo.jpg\"}]}]}"
'
install_mock file 'echo "image/jpeg"'
install_mock gdbus 'exit 0'
install_mock git 'printf "gitfallback@example.com\n"'

fallback_status=0
fallback_output="$(run_script GRAVATAR_SIZE="256" 2>&1)" || fallback_status=$?
assert_equals "blank email config falls back to git: exits 0" "0" "$fallback_status"
assert_contains "blank email config falls back to git: uses git email" "gitfallback@example.com" "$fallback_output"

printf 'cfguser\n' > "$FAKE_HOME/.config/gravatar-avatar-sync/username"
ws_user_status=0
ws_user_output="$(run_script GRAVATAR_USERNAME="   " GRAVATAR_SIZE="256" 2>&1)" || ws_user_status=$?
assert_equals "whitespace GRAVATAR_USERNAME falls back to username config: exits 0" "0" "$ws_user_status"
assert_contains "whitespace GRAVATAR_USERNAME falls back to username config: uses file user" "cfguser" "$ws_user_output"
rm -f "$MOCK_DIR/git"

# ---------------------------------------------------------------------------
# Scenario 4c: failing xrandr does not abort auto-detected size under pipefail
# ---------------------------------------------------------------------------

install_mock xrandr 'echo "Cant open display :99" >&2; exit 1'
xrandr_status=0
xrandr_output="$(env -u GRAVATAR_EMAIL -u GRAVATAR_USERNAME -u GRAVATAR_SIZE -u GRAVATAR_DEFAULT \
  -u GRAVATAR_PROVIDER \
  DISPLAY=":99" \
  GRAVATAR_EMAIL="test@example.com" \
  HOME="$FAKE_HOME" \
  XDG_CONFIG_HOME="$FAKE_HOME/.config" \
  XDG_DATA_HOME="$FAKE_HOME/.local/share" \
  PATH="$MOCK_DIR:$PATH" \
  bash -O inherit_errexit "$MAIN_SCRIPT" 2>&1)" || xrandr_status=$?
assert_equals "failing xrandr with inherit_errexit: exits 0" "0" "$xrandr_status"
assert_contains "failing xrandr with inherit_errexit: falls back to size=1024" "size=1024" "$xrandr_output"
rm -f "$MOCK_DIR/xrandr"

# ---------------------------------------------------------------------------
# Scenario 5: ShellCheck passes on all scripts (lint check as integration test)
# ---------------------------------------------------------------------------

if command -v shellcheck >/dev/null 2>&1; then
  mapfile -t shell_scripts < <(
    printf '%s\n' \
      "$MAIN_SCRIPT" \
      "$REPO_ROOT/install.sh" \
      "$REPO_ROOT/uninstall.sh"
    find "$REPO_ROOT/lib" "$REPO_ROOT/scripts" "$REPO_ROOT/tests" \
      -type f \( -name '*.sh' -o -name '*.bash' \)
  )
  if shellcheck -x --source-path=SCRIPTDIR "${shell_scripts[@]}" 2>&1; then
    pass_test "shellcheck passes on all shell scripts"
  else
    fail_test "shellcheck passes on all shell scripts"
  fi
else
  echo "SKIP: shellcheck not available"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

echo ""
echo "Integration test results: $pass passed, $fail failed"
(( fail == 0 ))
