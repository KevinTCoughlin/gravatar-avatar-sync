---
layout: page
title: Troubleshooting
nav_order: 4
permalink: /troubleshooting/
---

# Troubleshooting

## Avatar is not updating

**Check the service status:**

```bash
systemctl --user status gravatar-avatar-sync.service
```

**View recent logs:**

```bash
journalctl --user -u gravatar-avatar-sync.service -n 50
```

**Run manually to see live output:**

```bash
gravatar-avatar-sync
```

---

## No Gravatar identity configured

If the service exits without fetching an avatar, it likely cannot resolve your identity. Verify at least one identity source is set:

```bash
# Check username file
cat ~/.config/gravatar-avatar-sync/username

# Check email file
cat ~/.config/gravatar-avatar-sync/email

# Check global git email
git config --global user.email
```

See [Configuration]({{ site.baseurl }}/configuration/) for all supported identity sources.

---

## Avatar is downloaded but GNOME does not reflect it

The script updates AccountsService via D-Bus. If the GNOME lock screen or user menu still shows the old avatar, try:

```bash
# Restart the service to force a fresh sync
systemctl --user restart gravatar-avatar-sync.service
```

If the problem persists, confirm `gdbus` is installed and the system D-Bus is available:

```bash
gdbus call --system --dest org.freedesktop.Accounts --object-path /org/freedesktop/Accounts --method org.freedesktop.Accounts.FindUserByName "$USER"
```

For other login managers (SDDM, LightDM), log out and back in after a sync to pick up the updated `~/.face` file.

### "retrying at size" or "AccountsService refuses icons over 1048576 bytes"

AccountsService does not accept an icon file larger than 1 MiB. When the downloaded avatar is larger, the script requests it again at half the size, down to 256 px, and the summary line shows the size it settled on. If it is still too large at 256 px, the sync fails without changing anything. Upload a smaller image to Gravatar, or set a lower `GRAVATAR_SIZE` to skip the larger requests.

---

## Unable to reach system D-Bus

If you see `Unable to reach system D-Bus to set AccountsService icon`, check that `accounts-daemon` is running:

```bash
systemctl status accounts-daemon
```

The lines printed just above that message are `gdbus`'s own errors, one per distinct failure.

The script makes the call up to three times and stops at the first that works:

1. at `gdbus`'s default address (or `DBUS_SYSTEM_BUS_ADDRESS`, if you set it);
2. at `/run/dbus/system_bus_socket`, the standard path;
3. at `/run/host/run/dbus/system_bus_socket`, where Toolbox and distrobox containers see the host's bus. Ensure that path is accessible from inside the container.

Step 2 matters when the `gdbus` first on your `PATH` was built to look somewhere else. Homebrew's `gdbus` on Linux looks for the bus under Homebrew's own prefix (`/home/linuxbrew/.linuxbrew/var/run/dbus/system_bus_socket`) and reports `Error connecting: Could not connect: No such file or directory`. `command -v gdbus` shows which one is in use.

If your system keeps the socket somewhere else, set `SYSTEM_DBUS_SOCKET` to its path. For the timer, that means an `Environment=SYSTEM_DBUS_SOCKET=…` line in a drop-in for `gravatar-avatar-sync.service` (`systemctl --user edit gravatar-avatar-sync.service`).

---

## curl errors / network issues

The script fetches the avatar from `https://www.gravatar.com`. Ensure you have internet access and that `curl` is installed:

```bash
curl --version
curl -I "https://www.gravatar.com"
```

A `curl: (22) … 404 Not Found` error when using username-based config means the Gravatar profile could not be found or is private. Verify the username is correct at `https://gravatar.com/<username>`, or switch to email-based config.

---

## Unsupported image type

If the script exits with `Unsupported image type`, Gravatar returned an unexpected response (HTML or a redirect page) instead of an image. Set `GRAVATAR_DEFAULT=404` to get an explicit HTTP error that makes the root cause clearer:

```bash
GRAVATAR_DEFAULT=404 gravatar-avatar-sync
```

Then confirm your identity config is correct (see [Configuration]({{ site.baseurl }}/configuration/)).

---

## Permission denied writing ~/.face

If the script cannot write `~/.face` or `~/.face.icon`, the files may be owned by root or have restrictive permissions:

```bash
chmod 644 ~/.face ~/.face.icon
chown "$USER" ~/.face ~/.face.icon
```

---

## `systemctl --user` commands fail

If `systemctl --user` commands return an error like `Failed to connect to bus: No such file or directory`, the systemd user instance may not be running. Enable lingering for your account:

```bash
loginctl enable-linger "$USER"
```

---

## `file: command not found`

The `file` utility is required to detect the MIME type of the downloaded image. Install it:

```bash
# Fedora / RHEL
sudo dnf install file

# Debian / Ubuntu
sudo apt install file
```

---

## Timer not running

Check that the timer is enabled and active:

```bash
systemctl --user list-timers gravatar-avatar-sync.timer
systemctl --user status gravatar-avatar-sync.timer
```

If the timer is missing, re-run the installer:

```bash
./install.sh
```

---

## Reinstalling after uninstall

If you previously ran `./uninstall.sh` and want to reinstall:

```bash
git clone https://github.com/KevinTCoughlin/gravatar-avatar-sync.git
cd gravatar-avatar-sync
./install.sh
```

Your config files in `~/.config/gravatar-avatar-sync/` are preserved across uninstall/reinstall cycles.
