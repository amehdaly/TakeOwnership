#!/usr/bin/env bash

exec > /tmp/FixFolderOwnership.log 2>&1
set -x

# Current user and primary group
CURRENT_USER="$(id -un)"
CURRENT_GROUP="$(id -gn)"

# Ensure the script is not running as root
if [[ $EUID -eq 0 ]]; then
    kdialog --error "Run this script as a normal user, not as root."
    exit 1
fi

# Select directory
TARGET=$(kdialog --title "Restore Folder Ownership" \
    --getexistingdirectory "$HOME") || exit 0

[[ -z "$TARGET" ]] && exit 0

TARGET=$(realpath -e -- "$TARGET") || exit 1
OLD_OWNER=$(stat -c '%U' -- "$TARGET") || exit 1
OLD_GROUP=$(stat -c '%G' -- "$TARGET") || exit 1

# Protect critical system directories
case "$TARGET" in
    /|/usr|/usr/*|/etc|/etc/*|/boot|/boot/*|/var|/var/*|\
    /bin|/sbin|/lib|/lib64|/proc|/proc/*|/sys|/sys/*|\
    /dev|/dev/*|/run|/run/*|/home|/root|/root/*|/mnt|/media)
        kdialog --error "This is a protected system directory."
        exit 1
        ;;
esac

# Confirm operation
kdialog --title "Confirm Ownership Change" --yesno \
"Selected folder:

$TARGET

Current owner: $OLD_OWNER
Current group: $OLD_GROUP

New owner: $CURRENT_USER
New group: $CURRENT_GROUP

Ownership and user access permissions will be updated recursively.

Do you want to continue?" || exit 0

# Restore ownership and permissions
if pkexec /usr/bin/bash -c '
    set -e
    chown -hR -- "$1:$2" "$3"
    chmod -R u+rwX -- "$3"
' bash "$CURRENT_USER" "$CURRENT_GROUP" "$TARGET"; then

    kdialog --title "Operation Completed" --msgbox \
"Ownership and permissions successfully restored.

Folder: $TARGET
Owner: $CURRENT_USER
Group: $CURRENT_GROUP"

else
    kdialog --title "Operation Failed" --error \
"The operation failed or authorization was cancelled.
Some files may have been modified."
    exit 1
fi
