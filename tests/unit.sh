#!/usr/bin/env bash
# Unit tests for gravatar-avatar-sync library functions.
#
# These tests source the production modules directly — they must never
# re-implement the logic under test, otherwise they stay green while the
# shipped code diverges.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB_DIR="$REPO_ROOT/lib/gravatar-avatar-sync"
DISPLAY_LIB="$LIB_DIR/display.sh"

# shellcheck source=../lib/gravatar-avatar-sync/display.sh
source "$DISPLAY_LIB"
# shellcheck source=../lib/gravatar-avatar-sync/identity.sh
source "$LIB_DIR/identity.sh"
# shellcheck source=../lib/gravatar-avatar-sync/providers/gravatar.sh
source "$LIB_DIR/providers/gravatar.sh"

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

assert_in_range() {
  local desc="$1" min="$2" max="$3" actual="$4"
  if (( actual >= min && actual <= max )); then
    pass_test "$desc"
  else
    echo "  expected range: $min..$max, got: $actual"
    fail_test "$desc"
  fi
}

assert_succeeds() {
  local desc="$1"
  shift
  if "$@" 2>/dev/null; then
    pass_test "$desc"
  else
    fail_test "$desc"
  fi
}

assert_fails() {
  local desc="$1"
  shift
  if "$@" 2>/dev/null; then
    fail_test "$desc"
  else
    pass_test "$desc"
  fi
}

# ---------------------------------------------------------------------------
# display.sh — detect_avatar_size
# ---------------------------------------------------------------------------

size="$(bash -c "source '$DISPLAY_LIB'; detect_avatar_size")"
assert_in_range "detect_avatar_size returns value in [512, 2048]" 512 2048 "$size"
if [[ "$size" =~ ^[0-9]+$ ]]; then
  pass_test "detect_avatar_size returns an integer"
else
  echo "  got: '$size'"
  fail_test "detect_avatar_size returns an integer"
fi

# Failing xrandr under set -euo pipefail (e.g. stale DISPLAY in headless/SSH
# or Wayland) must fall back to the default size instead of aborting.
xrandr_fail_rc=0
xrandr_fail_size="$(bash -c '
  set -euo pipefail
  source "$1"
  xrandr() { echo "Can'\''t open display :99" >&2; return 1; }
  DISPLAY=":99" detect_avatar_size
' _ "$DISPLAY_LIB" 2>/dev/null)" || xrandr_fail_rc=$?
assert_equals "detect_avatar_size survives failing xrandr under set -euo pipefail" "0|1024" \
  "$xrandr_fail_rc|$xrandr_fail_size"

# Leading-zero scaling-factor must be read in base 10, not octal.
octal_scale_rc=0
octal_scale_out="$(bash -c '
  set -euo pipefail
  source "$1"
  gsettings() {
    case "$3" in
      scaling-factor) echo "uint32 08" ;;
      text-scaling-factor) echo "1.0" ;;
    esac
  }
  DISPLAY="" detect_avatar_size
' _ "$DISPLAY_LIB" 2>&1)" || octal_scale_rc=$?
assert_equals "detect_avatar_size parses leading-zero scaling-factor in base 10" "0|2048" \
  "$octal_scale_rc|$octal_scale_out"

# ---------------------------------------------------------------------------
# identity.sh — trim / normalize_email
# ---------------------------------------------------------------------------

assert_equals "trim strips leading/trailing whitespace" "johndoe" "$(trim "  johndoe  ")"
assert_equals "trim leaves clean values untouched"      "jane"    "$(trim "jane")"
assert_equals "trim strips tabs and newlines"           "user"    "$(trim "$(printf '\t user \n')")"
assert_equals "trim preserves inner spaces"             "a b"     "$(trim "  a b  ")"

assert_equals "email lowercased"                "user@example.com" "$(normalize_email "USER@EXAMPLE.COM")"
assert_equals "email mixed-case lowercased"     "test@host.org"    "$(normalize_email "Test@Host.Org")"
assert_equals "email leading/trailing stripped" "a@b.com"          "$(normalize_email "  a@b.com  ")"
assert_equals "email already clean"             "me@here.net"      "$(normalize_email "me@here.net")"
# xargs-based trimming used to abort on unbalanced quotes; the pure-bash
# implementation must not.
assert_equals "email with a quote is not mangled" "o'brien@example.com" \
  "$(normalize_email "  O'Brien@Example.com ")"
# A config file saved with CRLF line endings, or indented with a tab.
assert_equals "email CR and tab stripped" "a@b.com" "$(normalize_email $'\tA@B.com\r')"

# ---------------------------------------------------------------------------
# identity.sh — validation guards against URL/path injection
# ---------------------------------------------------------------------------

assert_succeeds "valid username accepted"            validate_username "john.doe-1_x"
assert_fails    "username with slash rejected"       validate_username "john/../admin"
assert_fails    "username with space rejected"       validate_username "john doe"
assert_fails    "empty username rejected"            validate_username ""
assert_succeeds "valid email accepted"               validate_email "user@example.com"
assert_fails    "email without domain dot rejected"  validate_email "user@example"
assert_fails    "email with space rejected"          validate_email "user @example.com"

# ---------------------------------------------------------------------------
# identity.sh — resolve_identity fallback with empty/whitespace sources
# ---------------------------------------------------------------------------

ID_TMP="$(mktemp -d)"

# Whitespace-only GRAVATAR_USERNAME must fall back to username config file.
printf 'fileuser\n' >"$ID_TMP/username"
USERNAME="   "
EMAIL=""
USERNAME_CONFIG_FILE="$ID_TMP/username"
EMAIL_CONFIG_FILE="$ID_TMP/no-email"
resolve_identity ""
assert_equals "whitespace USERNAME falls back to username config file" "fileuser" "$USERNAME"

# Whitespace-only CLI arg / GRAVATAR_EMAIL must fall back to email config file.
printf 'cfg@example.com\n' >"$ID_TMP/email"
USERNAME=""
EMAIL=""
USERNAME_CONFIG_FILE="$ID_TMP/no-username"
EMAIL_CONFIG_FILE="$ID_TMP/email"
GRAVATAR_EMAIL="   " resolve_identity "   "
assert_equals "whitespace CLI arg and GRAVATAR_EMAIL fall back to email config file" "cfg@example.com" "$EMAIL"

# Empty/whitespace email config file must fall back to git config user.email.
printf '   \n' >"$ID_TMP/empty-email"
# shellcheck disable=SC2329 # called by resolve_identity
git() {
  if [[ "$*" == *"user.email"* ]]; then
    printf 'git@example.com\n'
    return 0
  fi
  return 1
}
USERNAME=""
EMAIL=""
USERNAME_CONFIG_FILE="$ID_TMP/no-username"
EMAIL_CONFIG_FILE="$ID_TMP/empty-email"
GRAVATAR_EMAIL="" resolve_identity ""
assert_equals "whitespace-only email config file falls back to git config" "git@example.com" "$EMAIL"
unset -f git

# Missing git binary must not leak "git: command not found" on stderr.
no_git_err="$(bash -c '
  set -euo pipefail
  source "$1"
  PATH="/nonexistent"
  USERNAME="" EMAIL="" USERNAME_CONFIG_FILE="$2" EMAIL_CONFIG_FILE="$3" GRAVATAR_EMAIL=""
  resolve_identity ""
' _ "$LIB_DIR/identity.sh" "$ID_TMP/no-username" "$ID_TMP/no-email" 2>&1)"
assert_equals "missing git produces no stderr noise" "" "$no_git_err"

rm -rf "$ID_TMP"

# ---------------------------------------------------------------------------
# providers/gravatar.sh — URL construction
# ---------------------------------------------------------------------------

assert_equals "params appended with ? when URL has no query" \
  "https://example.com/photo.jpg?s=512&d=mp" \
  "$(_gravatar_append_params "https://example.com/photo.jpg" 512 mp)"

assert_equals "params appended with & when URL already has a query" \
  "https://example.com/photo.jpg?v=2&s=512&d=mp" \
  "$(_gravatar_append_params "https://example.com/photo.jpg?v=2" 512 mp)"

assert_equals "params inserted before fragment when URL has no query" \
  "https://example.com/photo.jpg?s=512&d=mp#top" \
  "$(_gravatar_append_params "https://example.com/photo.jpg#top" 512 mp)"

assert_equals "params inserted before fragment when URL already has a query" \
  "https://example.com/photo.jpg?v=2&s=512&d=mp#top" \
  "$(_gravatar_append_params "https://example.com/photo.jpg?v=2#top" 512 mp)"

assert_equals "question mark inside fragment is not treated as a query string" \
  "https://example.com/photo.jpg?s=512&d=mp#a?b" \
  "$(_gravatar_append_params "https://example.com/photo.jpg#a?b" 512 mp)"

# ---------------------------------------------------------------------------
# providers/gravatar.sh — profile JSON parsing
# ---------------------------------------------------------------------------

assert_equals "photo value preferred over thumbnailUrl" \
  "https://example.com/photo.jpg" \
  "$(_gravatar_photo_url_from_profile \
    '{"entry":[{"photos":[{"value":"https:\/\/example.com\/photo.jpg"}],"thumbnailUrl":"https:\/\/example.com\/thumb.jpg"}]}')"

assert_equals "falls back to thumbnailUrl when photos are absent" \
  "https://example.com/thumb.jpg" \
  "$(_gravatar_photo_url_from_profile '{"entry":[{"thumbnailUrl":"https:\/\/example.com\/thumb.jpg"}]}')"

assert_equals "falls back to thumbnailUrl when photos[0].value is empty" \
  "https://example.com/thumb.jpg" \
  "$(_gravatar_photo_url_from_profile '{"entry":[{"photos":[{"value":""}],"thumbnailUrl":"https:\/\/example.com\/thumb.jpg"}]}')"

assert_equals "uses subsequent photos[].value when photos[0].value is empty" \
  "https://example.com/photo2.jpg" \
  "$(_gravatar_photo_url_from_profile '{"entry":[{"photos":[{"value":""},{"value":"https:\/\/example.com\/photo2.jpg"}],"thumbnailUrl":"https:\/\/example.com\/thumb.jpg"}]}')"

assert_equals "falls back to thumbnailUrl when photos[0].value is whitespace" \
  "https://example.com/thumb.jpg" \
  "$(_gravatar_photo_url_from_profile '{"entry":[{"photos":[{"value":"   "}],"thumbnailUrl":"https:\/\/example.com\/thumb.jpg"}]}')"

assert_equals "uses subsequent photos[].value when photos[0].value is whitespace" \
  "https://example.com/photo2.jpg" \
  "$(_gravatar_photo_url_from_profile '{"entry":[{"photos":[{"value":"   "},{"value":"https:\/\/example.com\/photo2.jpg"}]}]}')"

assert_fails "multi-document profile JSON reports parse failure" \
  _gravatar_photo_url_from_profile $'{"entry":[{"photos":[{"value":"https://a.example/1.jpg"}]}]}\n{"entry":[{"photos":[{"value":"https://b.example/2.jpg"}]}]}'

# Reject profile photo URLs containing embedded newlines or control characters,
# including trailing newlines and NUL bytes that bash command substitution drops.
# shellcheck disable=SC2329 # called by gravatar_resolve_url
http_get_body() {
  printf '%s' '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\nbad"}]}]}'
}
PROVIDER_URL=""
assert_fails "gravatar_resolve_url rejects photo URL with newline" \
  gravatar_resolve_url alice "" 512 mp
# shellcheck disable=SC2329 # called by gravatar_resolve_url
http_get_body() {
  printf '%s' '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\n"}]}]}'
}
PROVIDER_URL=""
assert_fails "gravatar_resolve_url rejects photo URL with trailing newline" \
  gravatar_resolve_url alice "" 512 mp
# shellcheck disable=SC2329 # called by gravatar_resolve_url
http_get_body() {
  printf '%s' '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\n\n"}]}]}'
}
PROVIDER_URL=""
assert_fails "gravatar_resolve_url rejects photo URL with multiple trailing newlines" \
  gravatar_resolve_url alice "" 512 mp
# shellcheck disable=SC2329 # called by gravatar_resolve_url
http_get_body() {
  printf '%s' '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\u0000evil"}]}]}'
}
PROVIDER_URL=""
nul_err=""
nul_rc=0
nul_err="$(gravatar_resolve_url alice "" 512 mp 2>&1)" || nul_rc=$?
assert_equals "gravatar_resolve_url rejects photo URL with NUL byte cleanly" \
  "1|0" "$nul_rc|$(grep -c 'ignored null byte' <<<"$nul_err" || true)"
assert_fails "_gravatar_photo_url_from_profile rejects photo URL with trailing newline" \
  _gravatar_photo_url_from_profile '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\n"}]}]}'
assert_fails "_gravatar_photo_url_from_profile rejects photo URL with NUL byte" \
  _gravatar_photo_url_from_profile '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\u0000evil"}]}]}'
assert_fails "_gravatar_photo_url_from_profile rejects photo URL with bidi RLO" \
  _gravatar_photo_url_from_profile '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\u202e"}]}]}'
assert_fails "_gravatar_photo_url_from_profile rejects photo URL with bidi LRI" \
  _gravatar_photo_url_from_profile '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\u2066"}]}]}'
assert_fails "_gravatar_photo_url_from_profile rejects photo URL with bidi ALM" \
  _gravatar_photo_url_from_profile '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\u061c"}]}]}'
assert_fails "_gravatar_photo_url_from_profile rejects photo URL with bidi LRM" \
  _gravatar_photo_url_from_profile '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\u200e"}]}]}'
assert_fails "_gravatar_photo_url_from_profile rejects photo URL with bidi RLM" \
  _gravatar_photo_url_from_profile '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\u200f"}]}]}'
# shellcheck disable=SC2329 # called by gravatar_resolve_url
http_get_body() {
  printf '%s' '{"entry":[{"photos":[{"value":"https://example.com/a.jpg\u202epng"}]}]}'
}
PROVIDER_URL=""
bidi_err=""
bidi_rc=0
bidi_err="$(LC_ALL=C gravatar_resolve_url alice "" 512 mp 2>&1)" || bidi_rc=$?
assert_equals "gravatar_resolve_url rejects photo URL with bidi override under LC_ALL=C without echoing it" \
  "1|1" "$bidi_rc|$(grep -c 'Refusing invalid photo URL from Gravatar profile for username: alice' <<<"$bidi_err" || true)"
unset -f http_get_body

rc=0
url="$(_gravatar_photo_url_from_profile '{"entry":[{"photos":"invalid","thumbnailUrl":"https:\/\/example.com\/thumb.jpg"}]}')" || rc=$?
assert_equals "falls back to thumbnailUrl when photos is not an array" \
  "0|https://example.com/thumb.jpg" "$rc|$url"

rc=0
url="$(_gravatar_photo_url_from_profile '"User not found"')" || rc=$?
assert_equals "valid non-object profile JSON yields empty string instead of parse error" \
  "0|" "$rc|$url"

# Pretty-printed JSON broke the previous grep-based parser.
assert_equals "pretty-printed profile JSON is parsed" \
  "https://example.com/photo.jpg" \
  "$(_gravatar_photo_url_from_profile '{
     "entry": [
       {
         "hash": "abc",
         "photos": [ { "value": "https://example.com/photo.jpg", "type": "thumbnail" } ]
       }
     ]
   }')"

# An unrelated "value" key must not be mistaken for the photo URL.
assert_equals "unrelated value keys are ignored" \
  "https://example.com/photo.jpg" \
  "$(_gravatar_photo_url_from_profile '{
     "entry": [
       {
         "emails": [ { "primary": "true", "value": "someone@example.com" } ],
         "photos": [ { "value": "https://example.com/photo.jpg" } ]
       }
     ]
   }')"

assert_equals "profile without any photo yields empty string" \
  "" "$(_gravatar_photo_url_from_profile '{"entry":[{}]}')"

assert_fails "invalid profile JSON reports failure" \
  _gravatar_photo_url_from_profile 'not json at all'
assert_fails "empty profile body reports parse failure" _gravatar_photo_url_from_profile ""

# ---------------------------------------------------------------------------
# providers/gravatar.sh — email path builds the hashed avatar URL
# ---------------------------------------------------------------------------

expected_hash="0bc83cb571cd1c50ba6f3e8a78ef1346"  # md5("myemailaddress@example.com")
PROVIDER_URL=""
SOURCE_LABEL=""
gravatar_resolve_url "" "$(normalize_email "MyEmailAddress@Example.COM")" 512 mp
assert_equals "email path builds hashed avatar URL" \
  "https://www.gravatar.com/avatar/${expected_hash}?s=512&d=mp" "$PROVIDER_URL"
assert_equals "email path sets SOURCE_LABEL" "myemailaddress@example.com" "$SOURCE_LABEL"

PROVIDER_URL=""
assert_fails "empty identity reports failure" gravatar_resolve_url "" "" 512 mp

# A custom default image is a URL, sent URL-encoded as Gravatar requires.
PROVIDER_URL=""
gravatar_resolve_url "" "a@b.com" 256 "https://example.com/d.png?v=1&s=9"
assert_equals "custom default image URL is encoded" \
  "https://www.gravatar.com/avatar/$(printf '%s' a@b.com | md5sum | awk '{print $1}')?s=256&d=https%3A%2F%2Fexample.com%2Fd.png%3Fv%3D1%26s%3D9" \
  "$PROVIDER_URL"
assert_equals "named default styles are unchanged" "https://example.com/p.jpg?s=256&d=identicon" \
  "$(_gravatar_append_params "https://example.com/p.jpg" 256 identicon)"

# ---------------------------------------------------------------------------
# display.sh — parse_avatar_size (GRAVATAR_SIZE)
# ---------------------------------------------------------------------------

# Every valid size, with and without leading zeros: bash arithmetic would read
# "010" as octal 8 and reject "08" with "value too great for base".
mismatches=0
for (( n = 1; n <= 2048; n++ )); do
  for spelled in "$n" "0$n" "00$n"; do
    got="$(parse_avatar_size "$spelled" 2>/dev/null)" || got="rejected"
    if [[ "$got" != "$n" ]]; then
      (( mismatches++ )) || true
      (( mismatches <= 5 )) && echo "  parse_avatar_size '$spelled' gave '$got', want '$n'"
    fi
  done
done
assert_equals "parse_avatar_size reads 1-2048 in base 10, leading zeros too" 0 "$mismatches"

for bad in "" 0 00 2049 4096 99999 \
  18446744073709551617 99999999999999999999 \
  -1 +5 " 5" "5 " 1e3 0x10 "5 6" abc; do
  assert_fails "parse_avatar_size rejects '$bad'" parse_avatar_size "$bad"
done

# ---------------------------------------------------------------------------
# fetch.sh — http_curl transport policy
# ---------------------------------------------------------------------------

# shellcheck source=../lib/gravatar-avatar-sync/fetch.sh
source "$LIB_DIR/fetch.sh"
# shellcheck source=../lib/gravatar-avatar-sync/update.sh
source "$LIB_DIR/update.sh"

UNIT_TMP="$(mktemp -d)"
trap 'chmod -R u+w "$UNIT_TMP" 2>/dev/null; rm -rf "$UNIT_TMP"' EXIT

curl_args=""
# shellcheck disable=SC2329 # called by http_curl
curl() { curl_args="$*"; }
GRAVATAR_CURL_MAX_TIME=7 http_curl "https://example.com/x" -o out
for flag in "--fail" "--globoff" "--proto =https" "--proto-redir =https" "--max-time 7" \
  "--max-filesize 10485760" "https://example.com/x -o out"; do
  if [[ " $curl_args " == *" $flag "* ]]; then
    pass_test "http_curl passes '$flag'"
  else
    echo "  args: $curl_args"
    fail_test "http_curl passes '$flag'"
  fi
done
unset -f curl

# ---------------------------------------------------------------------------
# fetch.sh — fetch_avatar_fitting halves the size until the icon fits
# ---------------------------------------------------------------------------

# Stand-ins for the provider and the download: the "avatar" is as many bytes
# as AVATAR_BYTES_AT_<size> says, or ICON_MAX_BYTES when unset.
requested_sizes=""
# shellcheck disable=SC2329 # called by fetch_avatar_fitting
stub_resolve() {
  requested_sizes+="$3 "
  [[ -z "${STUB_RESOLVE_FAILS:-}" ]] || return 1
  PROVIDER_URL="https://cdn.example/avatar?s=$3"
}
# shellcheck disable=SC2329 # called by fetch_avatar_fitting
fetch_avatar() {
  [[ -z "${STUB_FETCH_FAILS:-}" ]] || return 1
  local size="${1##*s=}" var
  var="AVATAR_BYTES_AT_${size}"
  head -c "${!var:-$ICON_MAX_BYTES}" /dev/zero >"$2"
}

fitting() {
  requested_sizes=""
  FETCHED_SIZE=""
  fetch_avatar_fitting stub_resolve user "" "$1" mp "$UNIT_TMP/avatar" 2>"$UNIT_TMP/fitting.err"
}

fitting 2048
assert_equals "an icon of exactly 1 MiB is accepted at the first size" "2048|2048 " \
  "$FETCHED_SIZE|$requested_sizes"

AVATAR_BYTES_AT_2048=$(( ICON_MAX_BYTES + 1 )) AVATAR_BYTES_AT_1024=2000000 fitting 2048
assert_equals "an oversized icon is fetched again at half the size" "512|2048 1024 512 " \
  "$FETCHED_SIZE|$requested_sizes"

AVATAR_BYTES_AT_300=2000000 fitting 300
assert_equals "halving below 256 is clamped to 256" "256|300 256 " "$FETCHED_SIZE|$requested_sizes"

rc=0
AVATAR_BYTES_AT_512=2000000 AVATAR_BYTES_AT_256=2000000 fitting 512 || rc=$?
assert_equals "an icon still too large at 256 is an error" "1|512 256 " "$rc|$requested_sizes"
if grep -q "still 2000000 bytes at size 256" "$UNIT_TMP/fitting.err"; then
  pass_test "giving up says how large the icon still is"
else
  cat "$UNIT_TMP/fitting.err"
  fail_test "giving up says how large the icon still is"
fi

rc=0
AVATAR_BYTES_AT_128=2000000 fitting 128 || rc=$?
assert_equals "a size already at or below 256 is not retried" "1|128 " "$rc|$requested_sizes"

rc=0
STUB_RESOLVE_FAILS=1 fitting 512 || rc=$?
assert_equals "a provider failure is an error" "1" "$rc"
rc=0
STUB_FETCH_FAILS=1 fitting 512 || rc=$?
assert_equals "a download failure is an error" "1|512 " "$rc|$requested_sizes"

unset -f stub_resolve fetch_avatar
# shellcheck source=../lib/gravatar-avatar-sync/fetch.sh
source "$LIB_DIR/fetch.sh"

# ---------------------------------------------------------------------------
# fetch.sh — validate_mime
# ---------------------------------------------------------------------------

printf '\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89' >"$UNIT_TMP/i.png"
printf '\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00' >"$UNIT_TMP/i.jpg"
printf 'GIF89a\x01\x00\x01\x00\x00\x00\x00;' >"$UNIT_TMP/i.gif"
printf 'RIFF\x1a\x00\x00\x00WEBPVP8L\x0d\x00\x00\x00\x2f\x00\x00\x00\x10\x07\x10\x11\x11\x88\x88\xfe\x07\x00' >"$UNIT_TMP/i.webp"
for ext in png jpg gif webp; do
  assert_equals "validate_mime detects $ext" "$ext" "$(validate_mime "$UNIT_TMP/i.$ext")"
done
dash_mime="$(
  cd "$UNIT_TMP"
  cp i.png ./-avatar.png
  validate_mime -avatar.png
)"
assert_equals "validate_mime detects a dash-prefixed filename" "png" "$dash_mime"
# An HTML error page served with a 200 must not be installed as the icon.
printf '<!doctype html><title>Not found</title>' >"$UNIT_TMP/i.html"
assert_fails "validate_mime rejects an HTML page" validate_mime "$UNIT_TMP/i.html"
: >"$UNIT_TMP/empty"
assert_fails "validate_mime rejects an empty download" validate_mime "$UNIT_TMP/empty"

# ---------------------------------------------------------------------------
# update.sh — install_file_if_changed / write_local_files
# ---------------------------------------------------------------------------

printf 'one' >"$UNIT_TMP/src1"
printf 'two' >"$UNIT_TMP/src2"
dest="$UNIT_TMP/new/dir/avatar.png"

rc=0; install_file_if_changed "$UNIT_TMP/src1" "$dest" || rc=$?
assert_equals "install into a missing directory writes the file" "0|one" "$rc|$(cat "$dest")"
assert_equals "installed file is mode 0644" "644" "$(stat -c '%a' "$dest")"
rc=0; install_file_if_changed "$UNIT_TMP/src1" "$dest" || rc=$?
assert_equals "installing the same contents again reports unchanged" "1" "$rc"
rc=0; install_file_if_changed "$UNIT_TMP/src2" "$dest" || rc=$?
assert_equals "different contents replace the file" "0|two" "$rc|$(cat "$dest")"

dash_result="$(
  cd "$UNIT_TMP"
  printf 'one' > ./-avatar
  rc=0
  install_file_if_changed -avatar copy.png || rc=$?
  printf '%s|' "$rc"
  rc=0
  install_file_if_changed -avatar copy.png || rc=$?
  printf '%s' "$rc"
)"
assert_equals "a source starting with a dash installs once then reports unchanged" "0|1" "$dash_result"

mkdir "$UNIT_TMP/avatar-dir"
rc=0; install_file_if_changed "$UNIT_TMP/src1" "$UNIT_TMP/avatar-dir" 2>/dev/null || rc=$?
assert_equals "a directory destination fails without leaving a staged file inside" "2|" \
  "$rc|$(ls -A "$UNIT_TMP/avatar-dir")"

# When the destination parent is a regular file (or unwritable), mkdir/mktemp
# must return 2 immediately without invoking install with an empty destination.
printf 'not-a-dir' >"$UNIT_TMP/not-a-dir"
rc=0
install_err="$(install_file_if_changed "$UNIT_TMP/src1" "$UNIT_TMP/not-a-dir/avatar.png" 2>&1)" || rc=$?
assert_equals "a non-directory parent fails with code 2 and does not invoke install" "2|0" \
  "$rc|$(grep -c 'install:' <<<"$install_err" || true)"

# Calling install_file_if_changed directly under set -e must still return 2
# (not mktemp's exit 1, which means "already current").
direct_rc=0
direct_err="$(bash -c '
  set -euo pipefail
  source "$1"
  install_file_if_changed "$2" "$3"
' _ "$LIB_DIR/update.sh" "$UNIT_TMP/src1" "$UNIT_TMP/not-a-dir/avatar.png" 2>&1)" || direct_rc=$?
assert_equals "direct failure in mkdir/mktemp returns 2 without invoking install" "2|0" \
  "$direct_rc|$(grep -c 'install:' <<<"$direct_err" || true)"

if (( EUID != 0 )); then
  chmod a-w "$UNIT_TMP/new/dir"
  rc=0; install_file_if_changed "$UNIT_TMP/src1" "$dest" 2>/dev/null || rc=$?
  chmod u+w "$UNIT_TMP/new/dir"
  assert_equals "an unwritable directory is a write failure and keeps the old file" "2|two" \
    "$rc|$(cat "$dest")"
  assert_equals "a failed install leaves no staged file" "avatar.png" \
    "$(ls -A "$UNIT_TMP/new/dir")"
fi

real_home="$HOME"
HOME="$UNIT_TMP/home"
mkdir -p "$HOME"
final="$UNIT_TMP/avatars/me.png"
rc=0; write_local_files "$UNIT_TMP/src1" "$final" || rc=$?
assert_equals "first write reports a change and mirrors ~/.face and ~/.face.icon" "0|one|one|one" \
  "$rc|$(cat "$final")|$(cat "$HOME/.face")|$(cat "$HOME/.face.icon")"

# A mirror that went missing is restored, but the avatar itself is unchanged.
rm "$HOME/.face.icon"
rc=0; write_local_files "$UNIT_TMP/src1" "$final" || rc=$?
assert_equals "a restored mirror alone reports no change" "1|one" "$rc|$(cat "$HOME/.face.icon")"

# Many desktops link ~/.face.icon to ~/.face; that link must survive.
rm "$HOME/.face.icon"
ln -s .face "$HOME/.face.icon"
rc=0; write_local_files "$UNIT_TMP/src2" "$final" || rc=$?
assert_equals "an update through a ~/.face.icon symlink keeps the link" "0|two|link" \
  "$rc|$(cat "$HOME/.face.icon")|$([[ -L "$HOME/.face.icon" ]] && echo link)"

# The reverse link (~/.face -> .face.icon, common on KDE/SDDM) must survive too.
rm -f "$HOME/.face" "$HOME/.face.icon"
cp "$UNIT_TMP/src1" "$final"
cp "$UNIT_TMP/src1" "$HOME/.face.icon"
ln -s .face.icon "$HOME/.face"
rc=0; write_local_files "$UNIT_TMP/src2" "$final" || rc=$?
assert_equals "an update through a ~/.face symlink keeps the link" "0|two|link" \
  "$rc|$(cat "$HOME/.face")|$([[ -L "$HOME/.face" ]] && echo link)"

if (( EUID != 0 )); then
  chmod a-w "$HOME"
  rc=0; write_local_files "$UNIT_TMP/src1" "$final" 2>/dev/null || rc=$?
  chmod u+w "$HOME"
  assert_equals "a mirror that cannot be written is a write failure" "2" "$rc"
fi
HOME="$real_home"

# ---------------------------------------------------------------------------
# update.sh — update_accounts_service falls back across bus addresses
# ---------------------------------------------------------------------------

make_socket() {
  python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$1"
}

# gdbus stand-in: succeeds only on the address named by GDBUS_OK_ON
# ("default" for no DBUS_SYSTEM_BUS_ADDRESS), and logs each address it was
# given (to a file: it runs inside a command substitution).
gdbus_log="$UNIT_TMP/gdbus.log"
# shellcheck disable=SC2329 # called by _set_icon_file
gdbus() {
  local address="${DBUS_SYSTEM_BUS_ADDRESS:-default}"
  printf '%s;' "$address" >>"$gdbus_log"
  [[ "$address" == "${GDBUS_OK_ON:-}" ]] && return 0
  echo "Error: Could not connect: No such file or directory" >&2
  return 1
}

calls_reset() { : >"$gdbus_log"; }
sys_sock="$UNIT_TMP/system.sock"
host_sock="$UNIT_TMP/host.sock"

calls_reset
SYSTEM_DBUS_SOCKET="$sys_sock" HOST_DBUS_SOCKET="$host_sock" GDBUS_OK_ON=default \
  update_accounts_service /x.png
assert_equals "the default bus is tried first" "default;" "$(cat "$gdbus_log")"

rc=0; calls_reset
SYSTEM_DBUS_SOCKET="$sys_sock" HOST_DBUS_SOCKET="$host_sock" \
  update_accounts_service /x.png 2>"$UNIT_TMP/bus.err" || rc=$?
assert_equals "with no sockets present only the default bus is tried" "1|default;" "$rc|$(cat "$gdbus_log")"

make_socket "$sys_sock"
make_socket "$host_sock"
rc=0; calls_reset
SYSTEM_DBUS_SOCKET="$sys_sock" HOST_DBUS_SOCKET="$host_sock" GDBUS_OK_ON="unix:path=$host_sock" \
  update_accounts_service /x.png || rc=$?
assert_equals "the host socket is the last fallback" \
  "0|default;unix:path=$sys_sock;unix:path=$host_sock;" "$rc|$(cat "$gdbus_log")"

rc=0; calls_reset
SYSTEM_DBUS_SOCKET="$sys_sock" HOST_DBUS_SOCKET="$sys_sock" \
  update_accounts_service /x.png 2>"$UNIT_TMP/bus.err" || rc=$?
assert_equals "a host socket that is the system socket is not tried twice" \
  "1|default;unix:path=$sys_sock;" "$rc|$(cat "$gdbus_log")"
assert_equals "each distinct error is printed once" "1" \
  "$(grep -c 'Could not connect' "$UNIT_TMP/bus.err")"
unset -f gdbus

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

echo ""
echo "Unit test results: $pass passed, $fail failed"
(( fail == 0 ))
