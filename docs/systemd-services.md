# Systemd User Services

This document describes the user-level systemd services managed by this dotfiles repository.

**Location**: `dot_config/systemd/user/` -> `~/.config/systemd/user/`

## Table of Contents

- [Overview](#overview)
- [Service Categories](#service-categories)
- [Notification Templates](#notification-templates)
- [rclone Bisync Services](#rclone-bisync-services)
- [restic Backups](#restic-backups)
- [File Synchronization](#file-synchronization)
- [Media Services](#media-services)
- [Mount Services](#mount-services)
- [tmux Session Persistence](#tmux-session-persistence)
- [Management Commands](#management-commands)

## Overview

All services run as user services (not system-wide) and use standardized patterns:
- Failure notifications via desktop notifications and Telegram
- Success notifications for critical operations
- Environment files for configuration
- Helper scripts for complex logic

## Service Categories

| Category | Services | Purpose |
|----------|----------|---------|
| Cloud Backup | rclone-*-bisync | Bidirectional sync with cloud storage |
| Backup | restic-remote-backup, restic-remote-check | Versioned restic backups to an rclone remote (HDD backups run by hand) |
| File Sync | syncthing | Continuous file synchronization |
| Media | yt-mp3 | YouTube playlist to MP3 |
| Mounts | sshfs@ | SSHFS remote filesystem mounts |
| Utility | notification templates | Desktop notifications (failures also to Telegram) |

## Notification Templates

### failure-notification@.service

Sends a critical desktop notification when a service fails, then a Telegram
message with the host name, the unit and the last 15 lines of
`journalctl --user -u <unit>` (cut to Telegram's 4096 characters, keeping
the newest lines).

```ini
[Service]
Type=simple
ExecStart=/usr/bin/notify-send --urgency=critical --expire-time=5000 "'%i' systemd unit has failed. Use 'journalctl --user-unit=%i' to see details"
ExecStopPost=-/usr/bin/bash ${HOME}/bin/helper.bash telegram_unit_failed %i
```

`ExecStopPost` runs whether or not `notify-send` worked (a failure with no
graphical session still reaches Telegram), and `-` keeps a Telegram problem
from failing the notification unit. `helper.bash telegram_notify <text>`
sends any text the same way.

The bot token and the chat id are both read from the login keyring (the
chat id is not secret, but one store keeps the setup in one place and needs
no env file in this unit):

```bash
secret-tool store --label='telegram-bot token' service telegram-bot key token      # paste the BotFather token
secret-tool store --label='telegram-bot chat_id' service telegram-bot key chat_id  # e.g. your user id
```

If `secret-tool` is missing, the keyring is locked or either secret is not
stored, a warning goes to the journal and only the desktop notification is
sent. The token is passed to `curl` on stdin (`--config -`), so it never
appears in a process's arguments or in the log; `curl` gives up after 10
seconds.

### success-notification@.service

Sends a low-urgency desktop notification when a service succeeds (no
Telegram).

```ini
[Service]
Type=simple
ExecStart=/usr/bin/notify-send --urgency=low --expire-time=5000 "'%i' systemd unit has succeeded. Use 'journalctl --user-unit=%i' to see details"
```

**Usage in other services**:
```ini
[Unit]
OnFailure=failure-notification@%n
OnSuccess=success-notification@%n
```

## rclone Bisync Services

Bidirectional synchronization with cloud storage using rclone's bisync feature.

### Service Pairs

Each sync target has three files:
- `rclone-*-bisync.service` - Regular sync operation
- `rclone-*-bisync.timer` - Scheduled trigger
- `rclone-*-bisync-resync.service` - Full resync (recovery)

### Available Sync Targets

#### 1. Encrypted Cloud (rclone-encrypt-cloud-bisync)

Syncs encrypted data with cloud storage.

```bash
# Regular sync (via timer)
systemctl --user status rclone-encrypt-cloud-bisync.timer

# Manual sync
systemctl --user start rclone-encrypt-cloud-bisync.service

# Full resync (after conflicts)
systemctl --user start rclone-encrypt-cloud-bisync-resync.service
```

#### 2. Linux Cloud (rclone-linux-cloud-bisync)

Syncs Linux-related files with cloud storage.

```bash
systemctl --user status rclone-linux-cloud-bisync.timer
systemctl --user start rclone-linux-cloud-bisync.service
```

#### 3. Media Cloud (rclone-media-cloud-bisync)

Syncs media files with cloud storage.

```bash
systemctl --user status rclone-media-cloud-bisync.timer
systemctl --user start rclone-media-cloud-bisync.service
```

#### 4. Minecraft Local (rclone-minecraft-local-bisync)

Syncs Minecraft data locally (likely between machines or backup location).

```bash
systemctl --user status rclone-minecraft-local-bisync.timer
systemctl --user start rclone-minecraft-local-bisync.service
```

### Configuration

Services use environment files for configuration:

```ini
[Service]
EnvironmentFile=%h/.config/environment.d/rclone-bisync.conf
ExecStart=/usr/bin/bash ${HOME}/bin/helper.bash rclone_bisync ...
```

Environment variables typically include:
- `BISYNC_*_FILTERS_FILE` - Filter rules file path
- `BISYNC_*_SOURCE` - Source path/remote
- `BISYNC_*_TARGET` - Target path/remote

### Resync Services

When bisync encounters conflicts or errors, a full resync may be required:

```bash
# Check service logs for errors
journalctl --user -u rclone-encrypt-cloud-bisync.service

# Run full resync (takes longer, resolves conflicts)
systemctl --user start rclone-encrypt-cloud-bisync-resync.service
```

**Warning**: Resync can take a long time depending on data size.

## restic Backups

Versioned, encrypted backups of `BACKUP_RESTIC_SOURCE` (everything under it
minus the exclude file) with restic. Two targets:

| Kind | Command | Repository | Retention (default) | Runs |
|------|---------|------------|---------------------|------|
| `hdd` | `helper.bash restic_backup hdd <mountpoint> [--init]` | `<mountpoint>/restic` | `--keep-monthly 24 --keep-yearly 10` | by hand, when the disk is plugged in |
| `remote` | `helper.bash restic_backup remote <remote:path> [--init]` | `rclone:<remote:path>` | `--keep-daily 7 --keep-weekly 5 --keep-monthly 12 --keep-yearly 3` | `restic-remote-backup.timer` (daily, 12:00) |

`helper.bash restic_check <hdd|remote> <target>` runs
`restic check --read-data-subset=5%`; `restic-remote-check.timer` does this
for the remote monthly (1st, 18:00). Both timers are `Persistent=true`.

Each backup run:

1. `hdd`: fails unless `mountpoint -q <mountpoint>` succeeds. `remote`: fails
   unless the path names a configured rclone remote and `rclone about
   <Name>:` succeeds (the same check the bisync jobs use).
2. Checks the password command (below).
3. Opens the repository (`restic cat config`). A missing repository is an
   error unless `--init` was given, in which case `restic init` creates it.
   It is never created automatically.
4. `restic backup --tag <kind> --host $HOSTNAME --exclude-file <file>
   --one-file-system <source>`, then `restic forget --prune --tag <kind>
   --host $HOSTNAME <retention>`. `forget` is skipped when the backup fails.
   Every restic command is echoed to stderr first (the journal under
   systemd) and waits up to 30 minutes for a lock held by another run.

`--one-file-system` keeps other filesystems mounted below the source (sshfs,
FUSE, the backup disk itself) out of the backup. If parts of the source are
separate filesystems on purpose (for example btrfs subvolumes, which restic
counts as separate filesystems), set `BACKUP_RESTIC_ONE_FILE_SYSTEM=no`.

### Settings

Appended to `dot_config/environment.d/create_rclone-bisync.conf`
(`~/.config/environment.d/rclone-bisync.conf`), which the units load with
`EnvironmentFile=`. A run from a terminal reads any unset `BACKUP_RESTIC_*`
variable from the same file (plain `KEY=VALUE`, optionally quoted, no
`${VAR}` expansion); variables already set in the environment win.

| Variable | Value in the repo | Default if unset |
|----------|-------------------|------------------|
| `BACKUP_RESTIC_SOURCE` | `/Data/Everything` | required |
| `BACKUP_RESTIC_EXCLUDE_FILE` | `/Data/Everything/Personal/restic-backup-excludes.txt` | required |
| `BACKUP_RESTIC_ONE_FILE_SYSTEM` | `yes` | `yes` |
| `BACKUP_RESTIC_PASSWORD_COMMAND` | `secret-tool lookup service restic` | same |
| `BACKUP_RESTIC_REMOTE_TARGET` | `OneDrive:Backup/restic` (placeholder, remote not configured yet) | used by the units only |
| `BACKUP_RESTIC_HDD_RETENTION` | `--keep-monthly 24 --keep-yearly 10` | same |
| `BACKUP_RESTIC_REMOTE_RETENTION` | `--keep-daily 7 --keep-weekly 5 --keep-monthly 12 --keep-yearly 3` | same |

The env file is a chezmoi `create_` file: `chezmoi apply` writes it only when
it does not exist yet, so an existing machine must append the new lines by
hand.

### Password

`RESTIC_PASSWORD_COMMAND` is exported from `BACKUP_RESTIC_PASSWORD_COMMAND`
after the helper has checked that the command prints a password (the
password is never printed or exported itself). If the command fails or prints
nothing, a run from a terminal lets restic prompt; a run without a terminal
(systemd) fails. An explicit `RESTIC_PASSWORD` or `RESTIC_PASSWORD_FILE` in
the environment is used as is.

```bash
secret-tool store --label='restic' service restic   # asks for the password
```

### Exclude file

restic patterns, one per line (absolute paths, `**` for any depth, a bare
name matches at any depth). Converted from the old rclone filter exclusions:

```
/Data/Everything/Media/Music/**/*.jpg
/Data/Everything/Media/Music/**/*.jpeg
*-rclone-filtering.txt.md5
venv
.venv
.idea
```

### First runs

```bash
# HDD: create the repository on the disk, then back up (later runs drop --init)
helper.bash restic_backup hdd /run/media/$USER/<label> --init
helper.bash restic_check hdd /run/media/$USER/<label>

# Remote: configure the rclone remote first (rclone config), then
helper.bash restic_backup remote OneDrive:Backup/restic --init
systemctl --user daemon-reload
systemctl --user enable --now restic-remote-backup.timer restic-remote-check.timer
```

No `run_*` script enables the restic timers (the rclone timers are enabled
by hand too); the services have no `[Install]` section and only run from
their timers or `systemctl --user start`.

## File Synchronization

### syncthing.service

Continuous file synchronization daemon.

```ini
[Unit]
Description=Syncthing - Open Source Continuous File Synchronization
After=network.target

[Service]
ExecStart=/usr/bin/syncthing serve --no-browser --logflags=0
Restart=on-failure

[Install]
WantedBy=default.target
```

**Management**:
```bash
# Enable and start
systemctl --user enable --now syncthing.service

# Check status
systemctl --user status syncthing.service

# View logs
journalctl --user -u syncthing.service -f

# Web UI (default)
# http://localhost:8384
```

## Media Services

### yt-mp3.service / yt-mp3.timer

Downloads YouTube playlists as MP3 files.

```ini
[Unit]
Description=Download YouTube playlist as mp3
OnFailure=failure-notification@%n.service
OnSuccess=success-notification@%n.service

[Service]
Type=oneshot
ExecStart=%h/bin/yt_playlist_mp3.bash
```

**Management**:
```bash
# Check timer status
systemctl --user status yt-mp3.timer

# Manual run
systemctl --user start yt-mp3.service

# View logs
journalctl --user -u yt-mp3.service
```

## Mount Services

### sshfs@.service

Template service for SSHFS mounts.

```ini
[Unit]
Description=SSHFS mount for %I
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=%h/bin/sshfs-mount.sh start "%I"
ExecStop=%h/bin/sshfs-mount.sh stop "%I"
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
```

**Usage** (template service with instance name):
```bash
# Mount a specific target (e.g., "server")
systemctl --user start sshfs@server.service

# Unmount
systemctl --user stop sshfs@server.service

# Enable auto-mount on login
systemctl --user enable sshfs@server.service
```

The instance name (`%I`) is passed to `sshfs-mount.sh` which handles the actual mount configuration.

## tmux Session Persistence

Two separate mechanisms are involved. They are often confused.

| | Plugin persistence (tmux-resurrect + tmux-continuum) | Service lifetime (`tmux.service` / LaunchAgent) |
|---|---|---|
| What it does | Writes snapshot files: sessions, windows, layout/geometry, pane cwd, pane contents, selected programs (`$XDG_STATE_HOME/tmux/resurrect/`) | Decides which process tree owns the tmux server and when it starts |
| When | continuum autosave every 5 min, prefix + `C-s`/`C-r` manually | `tmux.service` start (`default.target`), LaunchAgent `RunAtLoad` |
| Can start a server | No, it runs only inside a running server | Yes: `bin/tmux_boot.bash` starts the server and runs resurrect's `restore.sh` |
| Survives | Files survive anything; they restore only layout and state | A server started by the unit lives in the unit's cgroup, not in a login session scope |
| Does not preserve | Running processes, unsaved editor buffers, work after the last snapshot | Nothing if the server was started elsewhere first |

Restore-side helpers:
- per-pane shell history files and `.last` files under `$XDG_STATE_HOME/tmux/panes/` (mode 0600, directory 0700);
- `bin/tmux_prefill_last_cmd.bash` (resurrect post-restore hook) types each pane's last command
  **without Enter**. It skips non-shell panes and empty or whitespace-only text. It refuses text
  containing any control byte (LF, CR, Tab, ESC, DEL, Ctrl+O, NUL, ...), because Readline/ZLE run
  the line on LF/CR/Ctrl+O even when the text is typed literally. Assumes default emacs keymaps in a
  UTF-8 locale; keys rebound by the user are out of scope;
- `bin/tmux_boot.bash` with a server already running: exits 0 and changes nothing. With no server:
  `cd`s to `$HOME` (launchd starts agents in `/`), creates `_tmux_boot_<pid>` with
  `TMUX_BOOT_RESTORE=1` (tmux.conf then keeps continuum's racing auto-restore off), runs the
  restore, and drops that session if real sessions came back, else renames it to `main`;
- bootstrap sessions (`_tmux_boot_<pid>`, `_main_boot_<pid>`) are killed by
  `bin/tmux_bootstrap_cleanup.bash` (post-restore hook) and never saved:
  `bin/tmux_resurrect_save_filter.bash` (post-save-layout hook) drops them, fills pane paths tmux
  reported empty from the pane shell (`/proc`, else `lsof`), and keeps `last` when only bootstrap
  sessions were left.

### Service ownership: what is and is not verified

`Type=forking` + `ExecStart=%h/bin/tmux_boot.bash`: if a tmux server already runs on the default
socket (for example started from a terminal inside a login `session-N.scope`), the boot script
exits 0 without starting anything. The unit then owns no process, and the existing server stays
in the login scope. Whether that server survives logout depends on logind `KillUserProcesses`,
the user manager and linger; a session scope alone does not imply loss.

`tests/test_tmux_preservation.bash` covers the script, prefill, hook and file-ownership behaviour
with a private socket and synthetic HOME/XDG. It does **not** cover the systemd lifecycle (cgroup
placement, active/dead state after each branch, boot with linger, logout). The suite reports
that as GAP. Real tmux + plugin runs need `tmux` installed and local plugin checkouts
(nothing is downloaded):

```bash
F_TMUX_PLUGIN_ROOT=/path/with/tpm,tmux-resurrect,tmux-continuum bash tests/test_tmux_preservation.bash
```

Plugin inputs must be clean git checkouts outside the host's runtime plugin dirs
(`~/.tmux/plugins`, `~/.config/tmux/plugins` are refused), with tpm at `TPM_TAG_SHA` from
`run_once_install-tpm-plugins.bash`. The suite copies them into its temp tree (never links),
logs each full SHA, and checks after the run that every source is byte-, mode- and
mtime-identical. Every tmux call goes through a guard that works out the socket the way tmux
does (`-S`, then `-L`, then `$TMUX`, then the default label, across option order and clusters)
and refuses anything outside the temp tree. The guard is first on the server's PATH, so pane
shells and resurrect's `run-shell` scripts reach it too. Before the first tmux call the suite
creates the socket parent `<temp>/tmuxtmp/tmux-UID` itself (0700, owned by the test user, not
a link): tmux does not create the parents of an explicit `-S` path. A test server is stopped
only after it reports the test socket and a tmux PID, on the normal path and in the exit trap.
The first owner-side native run (tmux 3.8) failed at server start on that missing socket
parent. The next one started the server but found no `.last` for `f_dev:1.0`: the Bash and
Zsh `_tmux_log_last_cmd` loggers resolved `#S:#I.#P` without a target, i.e. for the client's
active pane, so a command run in an inactive pane was recorded under another pane's position.
Both loggers now resolve the calling pane with `-t "$TMUX_PANE"` and skip when `TMUX_PANE` is
missing, not a `%<n>` pane ID, or unknown to tmux. The third run reached the end of the real
save, stop, boot and restore; its 6 failures were in the test's own assumptions, now fixed:
the prefill checks read `capture-pane -J` (long commands wrap at the pane width), and the
before/after inventory drops only each `window_layout`'s checksum and pane IDs (tmux gives
restored panes fresh `%N` IDs; the bootstrap session takes `%0`). Sizes, offsets, split
orientation, active flags, names and working directories are still compared, with negative
controls. The fourth run left two test-side failures, also fixed in the test only. tmux 3.8
prints `window_layout` as JSON (`{"V":2,...}`), which the legacy-only normaliser compared raw:
for JSON layouts it now replaces only each `"I":"%N"` pane ID value (pane index `i` and every
other field are compared verbatim), with the same negative controls for both formats. The
Zsh moved-pane fixture started `zsh -f` and sourced the logger with `precmd_functions` unset,
so the module's guard registered no hook; the fixture now sets the array first, as
`dot_zshrc` does, and a probe plus a negative control check the hook is really registered.
The fifth run passed the full plugin save, stop, boot and restore, the joined prefill, layout
geometry, active flags, working directories and the moved-pane logger. Its one failure was the
new Zsh probe itself: `${#${(M)precmd_functions:#...}}` reads false once other hooks are
registered beside the logger. The probe now compares the exact-match index
`${precmd_functions[(Ie)_tmux_log_last_cmd]}` to 0, with controls for the logger alone, among
other hooks, absent, and an unset array.

The agent runner has no systemd user manager, no container daemon and no user namespaces,
so these lifecycle checks stay open acceptance items until the owner either runs them or grants
a disposable systemd sandbox (a VM, or a container with systemd as PID 1, which needs a
privileged or cgroup-delegated runtime).

Smallest systemd verification option (owner-run, in a **disposable VM or systemd-booted
container with a throwaway user**, never against the owner's live server):

```bash
# as the throwaway user, with the repo's files deployed to its HOME
systemctl --user daemon-reload
systemctl --user start tmux.service                      # branch: no server
systemctl --user show -p ActiveState,SubState,MainPID,ControlGroup tmux.service
cat /proc/"$(tmux display-message -p '#{pid}')"/cgroup   # expect .../tmux.service
tmux list-sessions                                       # restored sessions, no _tmux_boot_*
systemctl --user stop tmux.service
tmux new-session -d -s unmanaged                         # branch: server already running
systemctl --user start tmux.service
systemctl --user show -p ActiveState,SubState tmux.service
cat /proc/"$(tmux display-message -p '#{pid}')"/cgroup   # still the login scope
tmux kill-server                                         # throwaway server only
# boot with linger / logout (root in the VM, throwaway user only)
systemctl --user enable tmux.service
loginctl enable-linger throwaway && reboot               # after boot, without logging in:
systemctl --machine=throwaway@ --user show -p ActiveState,SubState tmux.service
loginctl terminate-user throwaway                        # logout: server must survive with linger
systemctl --machine=throwaway@ --user show -p ActiveState,SubState tmux.service
```

### Owner maintenance transition (manual, owner-confirmed)

Moving a live server under `tmux.service` restarts it. Running programs, unsaved buffers and
anything after the last snapshot are lost. Do this only in a planned maintenance window, after
the deployed config includes the prefill/hook/boot fixes, with explicit owner confirmation at
step 3. Agents must not run it.

1. Prepare: save editor buffers, finish or stop running jobs, note what each pane runs.
2. Snapshot and back up: prefix + `C-s`, then
   `cp -a "${XDG_STATE_HOME:-$HOME/.local/state}/tmux" ~/tmux-state-backup-"$(date +%F)"` and
   `tmux list-windows -a > ~/tmux-inventory-before.txt`.
3. Stop the old server (owner-confirmed): `tmux kill-server`.
4. Start under the unit: `systemctl --user daemon-reload && systemctl --user start tmux.service`.
   Enabling at login (`systemctl --user enable tmux.service`) and boot without login
   (`loginctl enable-linger "$USER"`) are separate owner decisions.
5. Verify: `systemctl --user show -p ActiveState,SubState,ControlGroup tmux.service`, the server's
   `/proc/<pid>/cgroup` ends in `tmux.service`, `tmux list-windows -a` matches the inventory, and
   no `_tmux_boot_*` session is left. Prefilled commands wait for Enter.
6. Rollback if the unit fails: `systemctl --user stop tmux.service`, restore the backed-up state
   directory if needed, then start a server by hand and restore through tmux (restore.sh needs
   `$TMUX`, so never run it directly):
   `tmux new-session -d -s _rescue && tmux run-shell ~/.tmux/plugins/tmux-resurrect/scripts/restore.sh`.

## Management Commands

### Common Operations

```bash
# List all user services
systemctl --user list-units --type=service

# List all user timers
systemctl --user list-timers

# Reload after configuration changes
systemctl --user daemon-reload

# View logs for a service
journalctl --user -u <service-name> -f

# Check why a service failed
systemctl --user status <service-name>
journalctl --user -u <service-name> --since "1 hour ago"
```

### Enabling Services

After deploying with chezmoi:

```bash
# Apply chezmoi changes
chezmoi apply

# Reload systemd
systemctl --user daemon-reload

# Enable specific services
systemctl --user enable --now syncthing.service
systemctl --user enable --now rclone-encrypt-cloud-bisync.timer
```

### Debugging

```bash
# Test a service manually
systemctl --user start <service>.service

# Check exit status
systemctl --user show -p ExecMainStatus <service>.service

# View detailed logs
journalctl --user -u <service>.service -n 50 --no-pager

# Check environment
systemctl --user show-environment
```

## Service Dependencies

```
network-online.target
    └── sshfs@.service

default.target
    ├── tmux.service
    ├── syncthing.service
    ├── rclone-*-bisync.timer
    └── sshfs@.service (if enabled)

timers.target (once enabled by hand)
    ├── restic-remote-backup.timer → restic-remote-backup.service
    └── restic-remote-check.timer  → restic-remote-check.service
```

## Related Documentation

- [Repository Overview](repository-overview.md)
- [Helper Modules](../bin/helper/README.md) - Contains the `rclone_bisync`, `restic_backup` and `restic_check` commands
- [restic Documentation](https://restic.readthedocs.io/)
- [rclone Documentation](https://rclone.org/bisync/)
- [Syncthing Documentation](https://docs.syncthing.net/)
