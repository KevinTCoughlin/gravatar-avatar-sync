#!/usr/bin/env bash
# providers/gravatar.sh — Gravatar avatar URL provider
#
# Provider interface contract
# ===========================
# Every provider script placed in lib/gravatar-avatar-sync/providers/ must
# implement exactly one public function following this signature:
#
#   <provider_name>_resolve_url <username> <email> <size> <default_style>
#
# Arguments:
#   username      — Gravatar username (may be empty)
#   email         — Normalized (lower-case, trimmed) e-mail address (may be empty
#                   when username is provided)
#   size          — Integer pixel size requested from the CDN
#   default_style — Gravatar default-image style (e.g. "mp", "identicon")
#
# Contract:
#   • Set the global variable PROVIDER_URL to the resolved image URL on success.
#   • Set the global variable SOURCE_LABEL to a human-readable identity string
#     (shown in the completion message).
#   • Return exit code 0 on success.
#   • Print a human-readable error message to stderr and return non-zero on failure.
#   • Perform all HTTP requests via http_get_body/http_curl (lib/fetch.sh) so the
#     shared timeout, retry and TLS policy applies.
#
# To add a new provider (e.g. "libravatar"):
#   1. Create lib/gravatar-avatar-sync/providers/libravatar.sh
#   2. Implement libravatar_resolve_url() following the contract above.
#   3. Set GRAVATAR_PROVIDER=libravatar in the environment or a config file.

# Percent-encodes a query-parameter value. The default style may be a custom
# image URL, which Gravatar expects URL-encoded; its own "?" and "&" would
# otherwise become parameters of the avatar URL. Named styles pass unchanged.
_gravatar_uri_encode() {
  jq -rn --arg value "$1" '$value | @uri'
}

# Appends the size and default-style query parameters to an arbitrary photo URL,
# keeping any #fragment at the end as RFC 3986 requires.
_gravatar_append_params() {
  local url="$1" size="$2" default_style="$3" base="$1" fragment=""
  if [[ "$url" == *#* ]]; then
    base="${url%%#*}"
    fragment="#${url#*#}"
  fi
  if [[ "$base" == *\?* ]]; then
    printf '%s&s=%s&d=%s%s' "$base" "$size" "$default_style" "$fragment"
  else
    printf '%s?s=%s&d=%s%s' "$base" "$size" "$default_style" "$fragment"
  fi
}

# Extracts the photo URL from a Gravatar profile JSON document.
# Prefers the explicit photos[].value, falling back to thumbnailUrl.
# Returns 1 when the document is not parseable JSON and 2 when the selected
# photo URL contains whitespace or control characters (checked inside jq before
# bash command substitution can drop trailing newlines or NUL bytes).
_gravatar_photo_url_from_profile() {
  local profile_json="$1" url rc=0
  # jq succeeds without parsing a document when the input is blank.
  [[ "$profile_json" =~ [^[:space:]] ]] || return 1
  url="$(printf '%s' "$profile_json" |
    jq -rs '
      if length != 1 then
        error("expected single JSON document")
      else
        (.[0] | [(objects | .entry | arrays | .[0] | objects | ((.photos | arrays | .[] | objects | .value), .thumbnailUrl))]
          | map(select(type == "string" and test("[^[:space:]]")))
          | first // empty)
        | if (explode | any(. <= 32 or . == 127 or . == 1564 or . == 8206 or . == 8207
              or (. >= 8234 and . <= 8238) or (. >= 8294 and . <= 8297)))
            or test("[[:space:][:cntrl:]]") then
            halt_error(2)
          else
            .
          end
      end
    ' 2>/dev/null)" || rc=$?
  if (( rc != 0 )); then
    return "$rc"
  fi
  printf '%s' "$url"
}

gravatar_resolve_url() {
  local username="$1"
  local email="$2"
  local size="$3"
  local default_style
  local url=""
  default_style="$(_gravatar_uri_encode "$4")" || return 1

  if [[ -n "$username" ]]; then
    local profile_url profile_json parse_rc=0
    profile_url="https://gravatar.com/${username}.json"
    if ! profile_json="$(http_get_body "$profile_url")"; then
      echo "Failed to fetch Gravatar profile for username: $username" >&2
      return 1
    fi

    url="$(_gravatar_photo_url_from_profile "$profile_json")" || parse_rc=$?
    if (( parse_rc == 2 )); then
      echo "Refusing invalid photo URL from Gravatar profile for username: $username" >&2
      return 1
    elif (( parse_rc != 0 )); then
      echo "Could not parse Gravatar profile JSON for username: $username" >&2
      return 1
    fi
    if [[ -z "$url" ]]; then
      echo "Could not find photo URL in Gravatar profile for username: $username" >&2
      return 1
    fi
    if [[ "$url" != https://* ]]; then
      echo "Refusing non-HTTPS photo URL from Gravatar profile: $url" >&2
      return 1
    fi
    if [[ "$url" =~ [[:space:][:cntrl:]] ]]; then
      echo "Refusing invalid photo URL from Gravatar profile: $url" >&2
      return 1
    fi

    url="$(_gravatar_append_params "$url" "$size" "$default_style")"
    SOURCE_LABEL="$username"
  else
    if [[ -z "$email" ]]; then
      echo "No identity found. Set GRAVATAR_USERNAME, GRAVATAR_EMAIL, or config files." >&2
      return 1
    fi
    local hash
    hash="$(printf '%s' "$email" | md5sum | awk '{print $1}')"
    url="https://www.gravatar.com/avatar/${hash}?s=${size}&d=${default_style}"
    # shellcheck disable=SC2034
    SOURCE_LABEL="$email"
  fi

  # shellcheck disable=SC2034
  PROVIDER_URL="$url"
}
