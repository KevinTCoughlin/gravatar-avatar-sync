#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
TARGET_SCRIPT="$REPO_ROOT/bin/gravatar-avatar-sync"
MOCK_DIR="$SCRIPT_DIR/mocks"
SOCKET_READY_MAX_ATTEMPTS=10
SOCKET_READY_SLEEP_SECONDS=0.1

pass_count=0
fail_count=0

assert_file_exists() {
  local path="$1"
  if [[ ! -f "$path" ]]; then
    echo "Expected file to exist: $path"
    return 1
  fi
}

assert_contains() {
  local needle="$1"
  local haystack_file="$2"
  if ! grep -Fq "$needle" "$haystack_file"; then
    echo "Expected to find '$needle' in $haystack_file"
    echo "--- $haystack_file ---"
    cat "$haystack_file"
    return 1
  fi
}

setup_case_env() {
  CASE_ROOT="$(mktemp -d)"
  export HOME="$CASE_ROOT/home"
  export XDG_DATA_HOME="$CASE_ROOT/data"
  export PATH="$MOCK_DIR:$PATH"
  export MOCK_STATE_DIR="$CASE_ROOT/state"
  export GRAVATAR_USERNAME="integration-user"
  export GRAVATAR_SIZE="512"
  export MOCK_PROFILE_JSON='{"entry":[{"photos":[{"value":"https://cdn.example/avatar.png"}]}]}'
  # No bus sockets unless a test starts one: the machine's own must not count.
  export SYSTEM_DBUS_SOCKET="$CASE_ROOT/no-system-bus.sock"
  export HOST_DBUS_SOCKET="$CASE_ROOT/no-host-bus.sock"
  SOCKET_PIDS=()
  SOCKET_PATHS=()
  mkdir -p "$HOME" "$XDG_DATA_HOME" "$MOCK_STATE_DIR"
  STDOUT_FILE="$CASE_ROOT/stdout.log"
  STDERR_FILE="$CASE_ROOT/stderr.log"
}

teardown_case_env() {
  local pid path
  for pid in ${SOCKET_PIDS[@]+"${SOCKET_PIDS[@]}"}; do
    kill "$pid" >/dev/null 2>&1 || true
    wait "$pid" 2>/dev/null || true
  done
  for path in ${SOCKET_PATHS[@]+"${SOCKET_PATHS[@]}"}; do
    rm -f "$path"
  done
  SOCKET_PIDS=()
  SOCKET_PATHS=()
  rm -rf "$CASE_ROOT"
  unset HOST_DBUS_SOCKET SYSTEM_DBUS_SOCKET MOCK_MIME_TYPE
  unset MOCK_GDBUS_PRIMARY_RESULT MOCK_GDBUS_STANDARD_RESULT MOCK_GDBUS_FALLBACK_RESULT
  unset MOCK_IMAGE_OVERSIZE_ABOVE
}

run_sync() {
  local rc
  set +e
  "$TARGET_SCRIPT" >"$STDOUT_FILE" 2>"$STDERR_FILE"
  rc=$?
  set -e
  return "$rc"
}

test_success_primary_dbus_and_file_writes() {
  setup_case_env
  export MOCK_MIME_TYPE="image/png"
  export MOCK_GDBUS_PRIMARY_RESULT="success"

  run_sync || return 1

  assert_file_exists "$XDG_DATA_HOME/avatars/gravatar-avatar.png" || return 1
  assert_file_exists "$HOME/.face" || return 1
  assert_file_exists "$HOME/.face.icon" || return 1
  assert_contains "primary|" "$MOCK_STATE_DIR/gdbus-calls.log" || return 1
  if grep -Fq "fallback|" "$MOCK_STATE_DIR/gdbus-calls.log"; then
    echo "Did not expect fallback gdbus call on primary success"
    return 1
  fi
  assert_contains "Updated avatar from Gravatar for integration-user" "$STDOUT_FILE" || return 1
}

# Listens on a new Unix socket and prints nothing; the path is left in
# STARTED_SOCKET. <name> keeps the paths of one test apart.
start_unix_socket() {
  local name="$1" socket_path
  socket_path="${TMPDIR:-$CASE_ROOT}/gravatar-sync-$BASHPID-$name.sock"
  rm -f "$socket_path"
  TEST_SOCKET_PATH="$socket_path" python3 - <<'PY' &
import os
import socket
import time

path = os.environ["TEST_SOCKET_PATH"]
try:
    os.unlink(path)
except FileNotFoundError:
    pass
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
s.listen(1)
while True:
    time.sleep(1)
PY
  SOCKET_PIDS+=("$!")
  SOCKET_PATHS+=("$socket_path")
  STARTED_SOCKET="$socket_path"
  local attempt
  for ((attempt=0; attempt<SOCKET_READY_MAX_ATTEMPTS; attempt++)); do
    [[ -S "$socket_path" ]] && return 0
    sleep "$SOCKET_READY_SLEEP_SECONDS"
  done
  echo "Timed out waiting for the $name D-Bus socket to be ready"
  return 1
}

start_host_socket() {
  start_unix_socket host || return 1
  export HOST_DBUS_SOCKET="$STARTED_SOCKET"
}

start_system_socket() {
  start_unix_socket system || return 1
  export SYSTEM_DBUS_SOCKET="$STARTED_SOCKET"
}

assert_not_contains() {
  local needle="$1"
  local haystack_file="$2"
  if [[ -e "$haystack_file" ]] && grep -Fq "$needle" "$haystack_file"; then
    echo "Did not expect to find '$needle' in $haystack_file"
    echo "--- $haystack_file ---"
    cat "$haystack_file"
    return 1
  fi
}

count_lines_containing() {
  local needle="$1"
  local haystack_file="$2"
  grep -Fc "$needle" "$haystack_file" || true
}

test_success_fallback_dbus() {
  setup_case_env
  export MOCK_MIME_TYPE="image/jpeg"
  export MOCK_GDBUS_PRIMARY_RESULT="fail"
  export MOCK_GDBUS_FALLBACK_RESULT="success"
  start_host_socket || return 1

  run_sync || return 1

  assert_file_exists "$XDG_DATA_HOME/avatars/gravatar-avatar.jpg" || return 1
  assert_contains "primary|" "$MOCK_STATE_DIR/gdbus-calls.log" || return 1
  assert_contains "fallback|" "$MOCK_STATE_DIR/gdbus-calls.log" || return 1
}

# Homebrew's gdbus on Linux cannot find the system bus at its default address,
# although the bus is at the standard path.
test_success_standard_socket_when_default_address_fails() {
  setup_case_env
  export MOCK_MIME_TYPE="image/png"
  export MOCK_GDBUS_PRIMARY_RESULT="fail"
  export MOCK_GDBUS_STANDARD_RESULT="success"
  start_system_socket || return 1

  run_sync || return 1

  assert_contains "primary|" "$MOCK_STATE_DIR/gdbus-calls.log" || return 1
  assert_contains "standard|" "$MOCK_STATE_DIR/gdbus-calls.log" || return 1
  assert_not_contains "fallback|" "$MOCK_STATE_DIR/gdbus-calls.log" || return 1
  assert_contains "Updated avatar from Gravatar for integration-user" "$STDOUT_FILE" || return 1
  # The failed first attempt is not an error once another address worked.
  assert_not_contains "Error connecting" "$STDERR_FILE" || return 1
}

test_host_socket_is_tried_after_the_standard_socket() {
  setup_case_env
  export MOCK_MIME_TYPE="image/png"
  export MOCK_GDBUS_PRIMARY_RESULT="fail"
  export MOCK_GDBUS_STANDARD_RESULT="fail"
  export MOCK_GDBUS_FALLBACK_RESULT="success"
  start_system_socket || return 1
  start_host_socket || return 1

  run_sync || return 1

  assert_contains "standard|" "$MOCK_STATE_DIR/gdbus-calls.log" || return 1
  assert_contains "fallback|" "$MOCK_STATE_DIR/gdbus-calls.log" || return 1
  assert_not_contains "Error connecting" "$STDERR_FILE" || return 1
}

# /run/host can point back at / on a plain host, so the host socket is then
# the standard socket under another name.
test_host_socket_that_is_the_standard_socket_is_tried_once() {
  setup_case_env
  export MOCK_MIME_TYPE="image/png"
  export MOCK_GDBUS_PRIMARY_RESULT="fail"
  export MOCK_GDBUS_STANDARD_RESULT="fail"
  export MOCK_GDBUS_FALLBACK_RESULT="success"
  start_system_socket || return 1
  export HOST_DBUS_SOCKET="$CASE_ROOT/host-alias.sock"
  ln -s "$SYSTEM_DBUS_SOCKET" "$HOST_DBUS_SOCKET"

  if run_sync; then
    echo "Expected sync to fail: the only socket was tried and refused"
    return 1
  fi

  assert_not_contains "fallback|" "$MOCK_STATE_DIR/gdbus-calls.log" || return 1
  local calls
  calls="$(wc -l <"$MOCK_STATE_DIR/gdbus-calls.log")"
  if (( calls != 2 )); then
    echo "Expected 2 gdbus calls (default, standard), got $calls"
    cat "$MOCK_STATE_DIR/gdbus-calls.log"
    return 1
  fi
}

test_failure_reports_each_gdbus_error_once() {
  setup_case_env
  export MOCK_MIME_TYPE="image/png"
  export MOCK_GDBUS_PRIMARY_RESULT="fail"
  export MOCK_GDBUS_STANDARD_RESULT="fail"
  export MOCK_GDBUS_FALLBACK_RESULT="fail"
  start_system_socket || return 1
  start_host_socket || return 1

  if run_sync; then
    echo "Expected sync to fail when every address is refused"
    return 1
  fi

  local address
  for address in primary standard fallback; do
    if [[ "$(count_lines_containing "($address)" "$STDERR_FILE")" != 1 ]]; then
      echo "Expected one gdbus error for the $address address"
      cat "$STDERR_FILE"
      return 1
    fi
  done
  assert_contains "Unable to reach system D-Bus to set AccountsService icon." "$STDERR_FILE" || return 1
}

test_failure_unsupported_mime() {
  setup_case_env
  export MOCK_MIME_TYPE="text/plain"
  export MOCK_GDBUS_PRIMARY_RESULT="success"

  if run_sync; then
    echo "Expected sync to fail for unsupported MIME type"
    return 1
  fi

  assert_contains "Unsupported image type: text/plain" "$STDERR_FILE" || return 1
}

test_failure_unreachable_dbus() {
  setup_case_env
  export MOCK_MIME_TYPE="image/png"
  export MOCK_GDBUS_PRIMARY_RESULT="fail"

  if run_sync; then
    echo "Expected sync to fail when system D-Bus is unreachable"
    return 1
  fi

  assert_contains "Unable to reach system D-Bus to set AccountsService icon." "$STDERR_FILE" || return 1
}

test_oversized_avatar_is_fetched_smaller() {
  setup_case_env
  export GRAVATAR_SIZE="2048"
  export MOCK_IMAGE_OVERSIZE_ABOVE="512"
  export MOCK_MIME_TYPE="image/png"
  export MOCK_GDBUS_PRIMARY_RESULT="success"

  run_sync || return 1

  assert_contains "s=2048&" "$MOCK_STATE_DIR/curl-images.log" || return 1
  assert_contains "s=1024&" "$MOCK_STATE_DIR/curl-images.log" || return 1
  assert_contains "s=512&" "$MOCK_STATE_DIR/curl-images.log" || return 1
  local bytes
  bytes="$(wc -c <"$XDG_DATA_HOME/avatars/gravatar-avatar.png")"
  if (( bytes > 1048576 )); then
    echo "Expected an avatar AccountsService accepts, got $bytes bytes"
    return 1
  fi
  assert_contains "primary|" "$MOCK_STATE_DIR/gdbus-calls.log" || return 1
  assert_contains "(size=512)" "$STDOUT_FILE" || return 1
}

test_failure_avatar_too_large_at_every_size() {
  setup_case_env
  export GRAVATAR_SIZE="1024"
  export MOCK_IMAGE_OVERSIZE_ABOVE="0"
  export MOCK_MIME_TYPE="image/png"
  export MOCK_GDBUS_PRIMARY_RESULT="success"

  if run_sync; then
    echo "Expected sync to fail when the avatar never fits"
    return 1
  fi

  assert_contains "s=256&" "$MOCK_STATE_DIR/curl-images.log" || return 1
  assert_contains "AccountsService refuses icons over 1048576 bytes" "$STDERR_FILE" || return 1
  if [[ -e "$MOCK_STATE_DIR/gdbus-calls.log" ]]; then
    echo "Did not expect SetIconFile to be called with an oversized avatar"
    return 1
  fi
}

# Every request is HTTPS with --fail, and the address only ever leaves the
# machine as its hash: never in an argument that `ps` would show.
test_email_path_curl_policy_and_privacy() {
  setup_case_env
  unset GRAVATAR_USERNAME
  export GRAVATAR_EMAIL=$' Someone.Test@Example.ORG \r'
  export MOCK_MIME_TYPE="image/png"
  export MOCK_GDBUS_PRIMARY_RESULT="success"

  run_sync || return 1

  local argv_log="$MOCK_STATE_DIR/curl-argv.log" hash line
  assert_file_exists "$argv_log" || return 1
  while IFS= read -r line; do
    for flag in "--fail " "--globoff " "--proto =https " "--proto-redir =https " "--max-filesize "; do
      if [[ "$line" != *"$flag"* ]]; then
        echo "curl call without '$flag': $line"
        return 1
      fi
    done
    if [[ "$line" == *"http://"* ]]; then
      echo "plain-HTTP URL passed to curl: $line"
      return 1
    fi
  done <"$argv_log"
  if grep -Fiq "someone.test" "$argv_log"; then
    echo "e-mail address reached curl's command line"
    cat "$argv_log"
    return 1
  fi
  hash="$(printf '%s' "someone.test@example.org" | md5sum | awk '{print $1}')"
  assert_contains "https://www.gravatar.com/avatar/${hash}?s=512&d=mp" "$MOCK_STATE_DIR/curl-images.log" || return 1
}

# Gravatar takes a custom default image as a URL-encoded URL. Unencoded, its
# own query string split into parameters: here "&s=9" overrode the size.
test_custom_default_image_url_is_encoded() {
  setup_case_env
  unset GRAVATAR_USERNAME
  export GRAVATAR_EMAIL="someone@example.org"
  export GRAVATAR_DEFAULT="https://example.com/fallback image.png?v=1&s=9"
  export MOCK_MIME_TYPE="image/png"
  export MOCK_GDBUS_PRIMARY_RESULT="success"

  run_sync || return 1

  assert_contains "?s=512&d=https%3A%2F%2Fexample.com%2Ffallback%20image.png%3Fv%3D1%26s%3D9" \
    "$MOCK_STATE_DIR/curl-images.log" || return 1
  if grep -Fq "&s=9" "$MOCK_STATE_DIR/curl-images.log"; then
    echo "GRAVATAR_DEFAULT's query string leaked into the avatar URL"
    cat "$MOCK_STATE_DIR/curl-images.log"
    return 1
  fi
}

# The download is staged in a mktemp file that the EXIT trap removes, on
# success and on failure alike.
test_no_temp_files_left_behind() {
  setup_case_env
  export MOCK_GDBUS_PRIMARY_RESULT="success"
  export MOCK_MIME_TYPE="image/png"
  run_sync || return 1
  export MOCK_MIME_TYPE="text/html"
  if run_sync; then
    echo "Expected an HTML download to fail"
    return 1
  fi
  local leftovers
  leftovers="$(find "$HOME" "$XDG_DATA_HOME" -name '.*.??????' -print)"
  if [[ -n "$leftovers" ]]; then
    echo "Temporary files left behind:"
    printf '%s\n' "$leftovers"
    return 1
  fi
}

# A test runs as the condition of an `if`, where bash ignores `set -e`, so
# every step that can fail a test ends in `|| return 1`.
run_test() {
  local test_name="$1"
  if "$test_name"; then
    echo "PASS: $test_name"
    pass_count=$((pass_count + 1))
  else
    echo "FAIL: $test_name"
    fail_count=$((fail_count + 1))
  fi
  teardown_case_env
}

run_test test_success_primary_dbus_and_file_writes
run_test test_success_fallback_dbus
run_test test_success_standard_socket_when_default_address_fails
run_test test_host_socket_is_tried_after_the_standard_socket
run_test test_host_socket_that_is_the_standard_socket_is_tried_once
run_test test_failure_reports_each_gdbus_error_once
run_test test_failure_unsupported_mime
run_test test_failure_unreachable_dbus
run_test test_oversized_avatar_is_fetched_smaller
run_test test_failure_avatar_too_large_at_every_size
run_test test_email_path_curl_policy_and_privacy
run_test test_custom_default_image_url_is_encoded
run_test test_no_temp_files_left_behind

if [[ "$fail_count" -gt 0 ]]; then
  echo
  echo "Integration tests failed: $fail_count failed, $pass_count passed"
  exit 1
fi

echo
echo "Integration tests passed: $pass_count passed"
