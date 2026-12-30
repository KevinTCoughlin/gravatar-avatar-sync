#!/usr/bin/env bash
# update.sh — write avatar files and update AccountsService via D-Bus
#
# Exports:
#   install_file_if_changed <source> <dest>
#     Atomically installs <source> at <dest> (mode 0644) when the contents
#     differ. Returns 0 when <dest> was written, 1 when it was already current.
#
#   write_local_files <source> <final_file>
#     Installs <source> at <final_file>, ~/.face and ~/.face.icon.
#     Returns 0 when <final_file> changed, 1 when it was already current.
#
#   update_accounts_service <final_file>
#     Calls org.freedesktop.Accounts.User.SetIconFile via gdbus. When the call
#     fails on gdbus's default bus address, tries the standard system bus
#     socket and then the host socket (Toolbox/distrobox). Returns 0 as soon
#     as one call succeeds; otherwise prints gdbus's errors and returns 1.
#
# Tunables (environment):
#   SYSTEM_DBUS_SOCKET  standard socket (default /run/dbus/system_bus_socket)
#   HOST_DBUS_SOCKET    host socket (default /run/host/run/dbus/system_bus_socket)

# Writes to a temporary file in the destination directory and renames it into
# place so readers never observe a partially written avatar.
install_file_if_changed() {
  local source="$1"
  local dest="$2"
  local dest_dir staged
  # Keep relative paths beginning with a dash from being parsed as options.
  if [[ "$source" == -* ]]; then source="./$source"; fi
  if [[ "$dest" == -* ]]; then dest="./$dest"; fi

  if [[ -f "$dest" ]] && cmp -s "$source" "$dest"; then
    return 1
  fi

  dest_dir="$(dirname "$dest")"
  mkdir -p "$dest_dir" || return 2
  staged="$(mktemp "${dest_dir}/.$(basename "$dest").XXXXXX")" || return 2
  if ! install -m 0644 "$source" "$staged"; then
    rm -f "$staged"
    return 2
  fi
  if ! mv -fT "$staged" "$dest"; then
    rm -f "$staged"
    return 2
  fi
  return 0
}

write_local_files() {
  local source="$1"
  local final_file="$2"
  local rc changed=1

  rc=0
  install_file_if_changed "$source" "$final_file" || rc=$?
  if (( rc > 1 )); then
    return 2
  fi
  if (( rc == 0 )); then
    changed=0
  fi

  # Update non-symlink mirrors first so a symlink between ~/.face and
  # ~/.face.icon in either direction sees the refreshed target and survives.
  local mirror
  for mirror in "$HOME/.face" "$HOME/.face.icon"; do
    if [[ -L "$mirror" ]]; then
      continue
    fi
    rc=0
    install_file_if_changed "$final_file" "$mirror" || rc=$?
    if (( rc > 1 )); then
      return 2
    fi
  done

  for mirror in "$HOME/.face" "$HOME/.face.icon"; do
    if [[ ! -L "$mirror" ]]; then
      continue
    fi
    rc=0
    install_file_if_changed "$final_file" "$mirror" || rc=$?
    if (( rc > 1 )); then
      return 2
    fi
  done

  return "$changed"
}

_set_icon_file() {
  local user_path="$1" final_file="$2"
  gdbus call --system \
    --dest org.freedesktop.Accounts \
    --object-path "$user_path" \
    --method org.freedesktop.Accounts.User.SetIconFile "$final_file" >/dev/null
}

# A gdbus built with another runtime directory (Homebrew's on Linux) looks for
# the system bus under its own prefix and cannot connect, so the default
# address is not the only one worth trying.
update_accounts_service() {
  local final_file="$1"
  local user_path system_socket host_socket errors err
  user_path="/org/freedesktop/Accounts/User$(id -u)"
  system_socket="${SYSTEM_DBUS_SOCKET:-/run/dbus/system_bus_socket}"
  host_socket="${HOST_DBUS_SOCKET:-/run/host/run/dbus/system_bus_socket}"

  if errors="$(_set_icon_file "$user_path" "$final_file" 2>&1)"; then
    return 0
  fi

  if [[ -S "$system_socket" ]]; then
    if err="$(DBUS_SYSTEM_BUS_ADDRESS="unix:path=$system_socket" \
      _set_icon_file "$user_path" "$final_file" 2>&1)"; then
      return 0
    fi
    errors+=$'\n'"$err"
  fi

  # On a plain host /run/host can point back at /, which makes this the socket
  # that was just tried.
  if [[ -S "$host_socket" && ! "$host_socket" -ef "$system_socket" ]]; then
    if err="$(DBUS_SYSTEM_BUS_ADDRESS="unix:path=$host_socket" \
      _set_icon_file "$user_path" "$final_file" 2>&1)"; then
      return 0
    fi
    errors+=$'\n'"$err"
  fi

  # The same failure usually repeats on every address: print each line once.
  printf '%s\n' "$errors" | awk 'NF && !seen[$0]++' >&2
  echo "Unable to reach system D-Bus to set AccountsService icon." >&2
  return 1
}
