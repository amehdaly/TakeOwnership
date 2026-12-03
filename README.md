# Preview and Take Ownership

`take-ownership.sh` is a Bash utility for restoring ownership of a selected directory to the current user and their primary group. It can optionally restore owner access with `u+rwX`. It does not change file contents or intentionally rewrite group/other permission bits.

## Launching

Graphical interaction is the default, whether or not a directory argument is supplied. With no directory argument, the script opens KDE's folder chooser. With a directory argument, it opens the operation options directly.

The repository includes two KDE launch entries:

- `take-ownership-app.desktop` opens the utility from the application menu or as a desktop shortcut.
- `take-ownership.desktop` adds **Preview and Take Ownership** to Dolphin's directory context menu and passes the selected directory.

The launcher currently points to this checkout at `/mnt/F/code/Automation/TakeOwnership/take-ownership.sh`. Update its `Exec` path if the checkout moves. To install the application-menu entry for the current user, use `desktop-file-install --dir="$HOME/.local/share/applications" take-ownership-app.desktop`. Place or register the service entry using the KDE service-menu location supported by the installed Plasma version.

Use `--cli` for terminal-only prompts and output. `--gui` remains accepted for existing launchers. `--help` does not require a graphical session.

## Operations

The graphical options are:

- **Restore ownership recursively**: on by default. Changes only entries whose numeric UID or GID differs from the current user and primary group.
- **Restore user access permissions (`u+rwX`)**: off by default. Adds owner read/write access and directory traversal; `X` adds execute only to directories or entries that already have an execute bit. Symlinks are excluded from permission changes.
- **Fast mode**: off by default. Skips the detailed pre-operation preview and begins the guarded operation after confirmation. Progress remains indeterminate until batched work reports counts.

CLI options can be combined:

```bash
./take-ownership.sh --cli --dry-run /path/to/data
./take-ownership.sh --cli --fix-permissions /path/to/data
./take-ownership.sh --cli --fast /path/to/data
./take-ownership.sh --cli --fast --fix-permissions /path/to/data
```

`--dry-run` never changes files. It always performs the detailed scan, including when combined with `--fast`. If unprivileged inspection cannot read every entry, the utility requests read-only elevated access to complete the preview; it reports an error instead of presenting a partial preview as complete if that scan also fails.

Without `--fast`, the preview counts entries needing each selected operation and shows a small sample of ownership candidates. A complete preview is reused as a NUL-delimited manifest for the batched operation. If unprivileged scanning was incomplete, the privileged worker performs its own guarded traversal so inaccessible entries are not silently omitted.

## Safety

The utility rejects direct execution as root, directly selected symbolic links, critical system trees, and another user's home directory. Application data, Docker/container persistent data, Android/Waydroid data, a full home directory, mounted-volume roots, and unusual locations retain typed high-risk confirmation where applicable.

Traversal does not follow symbolic links and does not cross filesystem boundaries. Nested mountpoint directories, including bind mounts reported by `findmnt`, are pruned and not modified. Ownership changes use `chown -h`, which changes a symlink entry itself without following its target; permission correction skips symlink entries. Only entries whose UID/GID or requested owner permission bits need correction are selected, and filesystem changes are batched.

The preview warns about setuid/setgid bits that ownership changes may clear. Permission correction uses only `u+rwX`, never a blanket mode, and warns that `chmod` can affect effective ACL permissions even when ACL entries and group/other mode bits are retained. The utility does not make a backup. Cancelling an active operation stops the worker, but already completed batches remain changed; the final status warns that the result may be partial.

Graphical scans and modifications use an indeterminate KDE progress dialog with a cancel button. The final result reports the selected directory, assigned owner/group, completed ownership and permission entry counts, errors, skipped mountpoints/symlinks, elapsed time, and operation status. A failed required operation is reported as failed, not successful.

## Requirements

- Bash 4 or newer
- GNU findutils and coreutils (`find`, `xargs`, `chown`, `chmod`, `realpath`)
- util-linux (`findmnt`, `setsid`)
- For GUI mode: KDE `kdialog`, a session D-Bus helper (`qdbus6` or `qdbus`), and a graphical KDE session
- `pkexec` with a PolicyKit authentication agent for graphical elevation
- `sudo` is the fallback only for explicit `--cli` operation from an interactive terminal

No Python, Qt application framework, or third-party package is used by the utility.