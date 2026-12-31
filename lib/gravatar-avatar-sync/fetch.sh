#!/usr/bin/env bash
# fetch.sh — HTTP transport policy and image validation
#
# All outbound HTTP in this project goes through http_curl so that timeout,
# retry, TLS and size limits are applied uniformly.
#
# Exports:
#   http_curl <curl args...>       Hardened curl invocation (HTTPS only).
#   http_get_body <url>            Downloads <url> and prints the body.
#   fetch_avatar <url> <out_file>  Downloads <url> into <out_file>.
#   fetch_avatar_fitting <resolve_fn> <username> <email> <size> <default_style> <out_file>
#                                  Resolves and downloads the avatar, halving
#                                  the size until AccountsService will accept
#                                  the file. Sets FETCHED_SIZE.
#   validate_mime <file>           Prints png|jpg|gif|webp for the detected
#                                  MIME type; returns non-zero otherwise.
#
# Tunables (environment):
#   GRAVATAR_CURL_CONNECT_TIMEOUT, GRAVATAR_CURL_MAX_TIME,
#   GRAVATAR_CURL_RETRY, GRAVATAR_CURL_RETRY_DELAY, GRAVATAR_CURL_MAX_FILESIZE

http_curl() {
  curl \
    --fail \
    --silent \
    --show-error \
    --location \
    --globoff \
    --proto '=https' \
    --proto-redir '=https' \
    --connect-timeout "${GRAVATAR_CURL_CONNECT_TIMEOUT:-10}" \
    --max-time "${GRAVATAR_CURL_MAX_TIME:-45}" \
    --max-filesize "${GRAVATAR_CURL_MAX_FILESIZE:-10485760}" \
    --retry "${GRAVATAR_CURL_RETRY:-3}" \
    --retry-delay "${GRAVATAR_CURL_RETRY_DELAY:-2}" \
    --retry-all-errors \
    "$@"
}

http_get_body() {
  local url="$1"
  http_curl -- "$url"
}

fetch_avatar() {
  local url="$1"
  local output_file="$2"
  http_curl -o "$output_file" -- "$url"
}

# AccountsService refuses an icon file larger than 1 MiB, whatever its
# dimensions (ICON_FILE_MAX_SIZE in accountsservice's src/user.c). A large
# PNG at 1024-2048 px easily exceeds that, and SetIconFile would then fail on
# every run. Gravatar resizes server-side, so a smaller size is a new request.
ICON_MAX_BYTES=1048576
ICON_MIN_RETRY_SIZE=256

file_size_bytes() {
  local bytes
  bytes="$(wc -c <"$1")"
  printf '%s' "${bytes//[[:space:]]/}"
}

fetch_avatar_fitting() {
  local resolve_fn="$1" username="$2" email="$3" size="$4" default_style="$5"
  local out_file="$6"
  local bytes

  while true; do
    PROVIDER_URL=""
    "$resolve_fn" "$username" "$email" "$size" "$default_style" || return 1
    fetch_avatar "$PROVIDER_URL" "$out_file" || return 1

    bytes="$(file_size_bytes "$out_file")"
    if (( bytes <= ICON_MAX_BYTES )); then
      # shellcheck disable=SC2034 # read by the caller
      FETCHED_SIZE="$size"
      return 0
    fi
    if (( size <= ICON_MIN_RETRY_SIZE )); then
      echo "Avatar is still ${bytes} bytes at size ${size}; AccountsService refuses icons over ${ICON_MAX_BYTES} bytes." >&2
      return 1
    fi

    size=$(( size / 2 ))
    if (( size < ICON_MIN_RETRY_SIZE )); then
      size="$ICON_MIN_RETRY_SIZE"
    fi
    echo "Avatar is ${bytes} bytes, over AccountsService's ${ICON_MAX_BYTES}-byte limit; retrying at size ${size}." >&2
  done
}

validate_mime() {
  local file="$1"
  local mime_type ext
  mime_type="$(file --mime-type -b "$file")"
  case "$mime_type" in
    image/png)  ext="png"  ;;
    image/jpeg) ext="jpg"  ;;
    image/gif)  ext="gif"  ;;
    image/webp) ext="webp" ;;
    *)
      echo "Unsupported image type: $mime_type" >&2
      return 1
      ;;
  esac
  printf '%s' "$ext"
}
