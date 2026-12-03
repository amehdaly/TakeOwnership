#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

PATH=/usr/sbin:/usr/bin:/sbin:/bin
readonly PATH
readonly TITLE='Preview and Take Ownership'
readonly nl=$'\n'
start_ns=$(date +%s%N)

gui=true
dry_run=false
fast=false
fix_permissions=false
ownership=true
folder=''
scan_errors=''
ownership_manifest=''
permission_manifest=''
special_manifest=''
entry_manifest=''
symlink_manifest=''
progress_file=''
operation_log=''
worker_status_file=''
worker_ownership_list=''
worker_permission_list=''
scan_count_file=''
progress_service=''
progress_object=''
qdbus_command=''
was_cancelled=false

cleanup() {
    local temporary_file
    for temporary_file in "$scan_errors" "$ownership_manifest" "$permission_manifest" "$special_manifest" "$entry_manifest" "$symlink_manifest" "$progress_file" "$operation_log" "$worker_status_file" "$worker_ownership_list" "$worker_permission_list"; do
        [[ -z "$temporary_file" ]] || rm -f -- "$temporary_file"
    done
}
trap cleanup EXIT

usage() {
    cat <<'USAGE'
Usage: take-ownership.sh [OPTIONS] [DIRECTORY]

Preview and restore ownership of DIRECTORY to the current user and primary
group. GUI mode is the default, including when DIRECTORY is supplied.

Options:
  -n, --dry-run       Show an accurate preview without making changes
      --fast          Skip the detailed preview before applying changes
      --fix-permissions  Also apply u+rwX where needed
      --gui           Use graphical interaction (the default)
      --cli           Use terminal-only interaction
  -h, --help          Show this help
USAGE
}

show_error() {
    if $gui && command -v kdialog >/dev/null 2>&1 && [[ -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
        kdialog --error "$1" --title "$TITLE"
    else
        printf 'Error: %s\n' "$1" >&2
    fi
}

show_info() {
    if $gui && [[ -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
        kdialog --msgbox "$1" --title "$TITLE"
    else
        printf '%s\n' "$1"
    fi
}

select_privilege() {
    if command -v pkexec >/dev/null 2>&1; then
        privilege=(pkexec)
    elif ! $gui && [[ -t 0 ]] && command -v sudo >/dev/null 2>&1; then
        privilege=(sudo)
    else
        show_error 'pkexec is required for GUI operation. In a terminal, use --cli with sudo available.'
        return 1
    fi
    if [[ ${privilege[0]} == sudo ]]; then
        if ! sudo -v; then
            show_error 'Sudo authentication failed or was cancelled.'
            return 1
        fi
        privilege=(sudo -n)
    fi
}

decode_mount_target() {
    local encoded=$1 decoded='' character byte
    while [[ -n "$encoded" ]]; do
        if [[ ${encoded:0:2} == '\x' && ${encoded:2:2} =~ ^[[:xdigit:]]{2}$ ]]; then
            byte=${encoded:2:2}
            printf -v character '%b' "\\x$byte"
            decoded+=$character
            encoded=${encoded:4}
        else
            decoded+=${encoded:0:1}
            encoded=${encoded:1}
        fi
    done
    REPLY=$decoded
}

open_progress() {
    local label=$1 reference
    if command -v qdbus6 >/dev/null 2>&1; then
        qdbus_command=$(command -v qdbus6)
    elif command -v qdbus >/dev/null 2>&1; then
        qdbus_command=$(command -v qdbus)
    else
        return 1
    fi
    reference=$(kdialog --progressbar "$label" --title "$TITLE") || return 1
    progress_service=${reference%% *}
    progress_object=${reference#* }
    [[ -n "$progress_service" && -n "$progress_object" ]] || return 1
    "$qdbus_command" "$progress_service" "$progress_object" showCancelButton true >/dev/null || return 1
    "$qdbus_command" "$progress_service" "$progress_object" setMaximum 0 >/dev/null || return 1
}

close_progress() {
    if [[ -n "$progress_service" && -n "$progress_object" ]]; then
        "$qdbus_command" "$progress_service" "$progress_object" close >/dev/null 2>&1 || true
    fi
    progress_service=''
    progress_object=''
}

run_monitored() {
    local label=$1 logfile=$2 own_done=0 permission_done=0 progress_counts cancelled scanned
    shift 2
    was_cancelled=false
    if ! $gui; then
        printf '%s\n' "$label" >&2
        "$@" >"$logfile" 2>&1
        return $?
    fi
    if ! open_progress "$label"; then
        close_progress
        show_error 'Could not open the KDE progress dialog.'
        return 1
    fi
    worker_status_file=$(mktemp)
    : > "$worker_status_file"
    setsid --wait /usr/bin/bash -c '
        status_file=$1
        shift
        "$@"
        status=$?
        printf "%s\\n" "$status" > "$status_file"
        exit "$status"
    ' take-ownership-monitor "$worker_status_file" "$@" >"$logfile" 2>&1 &
    local worker_pid=$!
    while [[ ! -s "$worker_status_file" ]] && kill -0 "$worker_pid" 2>/dev/null; do
        cancelled=$("$qdbus_command" "$progress_service" "$progress_object" wasCancelled 2>/dev/null || printf 'true')
        if [[ "$cancelled" == true ]]; then
            was_cancelled=true
            kill -TERM -- "-$worker_pid" 2>/dev/null || kill -TERM "$worker_pid" 2>/dev/null || true
            sleep 0.5
            kill -KILL -- "-$worker_pid" 2>/dev/null || kill -KILL "$worker_pid" 2>/dev/null || true
            break
        fi
        if [[ -n "$scan_count_file" ]]; then
            scanned=$(wc -c < "$scan_count_file")
            "$qdbus_command" "$progress_service" "$progress_object" setLabelText \
                "$label${nl}Entries scanned: $scanned${nl}Total unknown" >/dev/null 2>&1 || true
        elif [[ -n "$progress_file" && -s "$progress_file" ]]; then
            progress_counts=$(awk '$1 == "O" { owner += $2 } $1 == "P" { perms += $2 } END { printf "%d %d", owner, perms }' "$progress_file")
            read -r own_done permission_done <<< "$progress_counts"
            "$qdbus_command" "$progress_service" "$progress_object" setLabelText \
                "$label${nl}Ownership entries processed: $own_done${nl}Permission entries processed: $permission_done" >/dev/null 2>&1 || true
        else
            "$qdbus_command" "$progress_service" "$progress_object" setLabelText "$label${nl}Total unknown" >/dev/null 2>&1 || true
        fi
        sleep 0.3
    done
    local worker_status=0
    wait "$worker_pid" || worker_status=$?
    close_progress
    rm -f -- "$worker_status_file"
    worker_status_file=''
    if $was_cancelled; then
        return 130
    fi
    return "$worker_status"
}

is_within() {
    local path=$1 root=$2
    [[ "$path" == "$root" || "$path" == "$root/"* ]]
}

while (( $# > 0 )); do
    case $1 in
        -n|--dry-run)
            dry_run=true
            ;;
        --fast)
            fast=true
            ;;
        --fix-permissions)
            fix_permissions=true
            ;;
        --gui)
            gui=true
            ;;
        --cli)
            gui=false
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            if (( $# > 1 )); then
                show_error 'Only one directory can be processed at a time.'
                exit 2
            fi
            if (( $# == 1 )); then
                folder=$1
            fi
            break
            ;;
        -*)
            show_error "Unknown option: $1"
            usage >&2
            exit 2
            ;;
        *)
            if [[ -n "$folder" ]]; then
                show_error 'Only one directory can be processed at a time.'
                exit 2
            fi
            folder=$1
            ;;
    esac
    shift
done

if (( EUID == 0 )); then
    show_error 'Refusing to run directly as root.'
    exit 1
fi

if $gui && [[ -z ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
    printf 'Error: GUI mode requires a graphical session. Use --cli for terminal-only operation.\n' >&2
    exit 1
fi

if $gui && ! command -v kdialog >/dev/null 2>&1; then
    printf 'Error: KDialog is required for GUI mode. Use --cli in a terminal.\n' >&2
    exit 1
fi

if [[ -z "$folder" ]]; then
    if $gui; then
        folder=$(kdialog --getexistingdirectory "$HOME" --title 'Choose a folder to inspect') || exit 0
    else
        usage >&2
        exit 2
    fi
fi

# A directly selected symlink is too easy to mistake for the directory it targets.
selected=${folder%/}
[[ -n "$selected" ]] || selected=/
while [[ "$selected" != / && "$selected" == */ ]]; do
    selected=${selected%/}
done
if [[ -L "$selected" ]]; then
    show_error "Refusing a symbolic-link selection:${nl}$folder${nl}${nl}Select the real directory explicitly."
    exit 1
fi
if [[ ! -d "$folder" ]]; then
    show_error "The selected directory is not valid:${nl}$folder"
    exit 1
fi

folder=$(realpath -e -- "$folder") || {
    show_error 'Could not resolve the selected directory.'
    exit 1
}
home=$(realpath -e -- "$HOME") || home=$HOME
readonly folder home

# Never offer a recursive ownership operation on core operating-system trees.
blocked_reason=''
case "$folder" in
    /|/bin|/bin/*|/boot|/boot/*|/dev|/dev/*|/etc|/etc/*|/lib|/lib/*|/lib64|/lib64/*|/proc|/proc/*|/root|/root/*|/sbin|/sbin/*|/sys|/sys/*|/usr|/usr/*|/var|/var/*)
        blocked_reason='This is a core system or system application-data tree.'
        ;;
    /run|/run/*)
        if ! is_within "$folder" "/run/media/$(id -un)"; then
            blocked_reason='This is a runtime system tree.'
        fi
        ;;
    /home)
        blocked_reason='Changing every home directory is not safe.'
        ;;
    /home/*)
        if ! is_within "$folder" "$home"; then
            blocked_reason="This belongs to a different home tree."
        fi
        ;;
esac
if [[ -n "$blocked_reason" ]]; then
    show_error "Refusing to change ownership recursively:${nl}$folder${nl}${nl}$blocked_reason${nl}Use a purpose-specific recovery procedure instead."
    exit 1
fi

user=$(id -un)
group=$(id -gn)
uid=$(id -u)
gid=$(id -g)
readonly user group uid gid

# Application data, Android/Waydroid data, broad personal roots, and unusual
# locations require a typed acknowledgement rather than a single click.
sensitive_reason=''
lower_folder=${folder,,}
case "$lower_folder" in
    *waydroid*)
        sensitive_reason='The path appears to contain Waydroid data, whose numeric Android UIDs are operationally significant.'
        ;;
    */android/data|*/android/data/*|*/android/obb|*/android/obb/*)
        sensitive_reason='The path appears to contain Android application data with ownership-sensitive numeric UIDs.'
        ;;
    */docker|*/docker/*|*/containers/storage|*/containers/storage/*|*/containerd|*/containerd/*)
        sensitive_reason='The path appears to contain Docker or container persistent data with ownership-sensitive IDs.'
        ;;
esac

if [[ -z "$sensitive_reason" ]]; then
    for app_root in \
        "$home/.cache" \
        "$home/.config" \
        "$home/.local" \
        "$home/.var" \
        "$home/.android" \
        "$home/.mozilla" \
        "$home/.steam" \
        "$home/.thunderbird"; do
        if is_within "$folder" "$app_root"; then
            sensitive_reason='This is an application-data tree; changing stored ownership can break applications or containers.'
            break
        fi
    done
fi

if [[ -z "$sensitive_reason" && "$folder" == "$home" ]]; then
    sensitive_reason='This is your entire home directory, including application data.'
fi
if [[ -z "$sensitive_reason" && ( "$folder" == /mnt || "$folder" == /media || "$folder" == "/run/media/$user" ) ]]; then
    sensitive_reason='This is a broad mount-parent directory rather than a single data folder.'
fi
if [[ -z "$sensitive_reason" ]] && command -v findmnt >/dev/null 2>&1; then
    mount_root=$(findmnt --raw -n -o TARGET -T "$folder" 2>/dev/null || true)
    if [[ -n "$mount_root" && "$folder" == "$mount_root" ]]; then
        sensitive_reason='This is the root of a mounted filesystem, so the change would cover the entire volume.'
    fi
fi
if [[ -z "$sensitive_reason" ]] && \
   ! is_within "$folder" "$home" && \
   ! is_within "$folder" /mnt && \
   ! is_within "$folder" /media && \
   ! is_within "$folder" "/run/media/$user"; then
    sensitive_reason='This location is outside your home and the usual removable-media mount points.'
fi

if $gui; then
    selection=$(kdialog --checklist \
        'Choose the operations for this directory:' \
        ownership 'Restore ownership recursively' on \
        permissions 'Restore user access permissions (u+rwX)' off \
        fast 'Fast mode (skip detailed preview)' off \
        --separate-output --title "$TITLE") || exit 0
    ownership=false
    fix_permissions=false
    fast=false
    while IFS= read -r choice; do
        case "$choice" in
            ownership) ownership=true ;;
            permissions) fix_permissions=true ;;
            fast) fast=true ;;
        esac
    done <<< "$selection"
fi

if ! command -v findmnt >/dev/null 2>&1; then
    show_error 'findmnt is required to detect nested and bind-mounted filesystems safely.'
    exit 1
fi

mount_targets=()
mount_list=$(findmnt --raw --noheadings --output TARGET) || {
    show_error 'Could not enumerate mount points safely.'
    exit 1
}
while IFS= read -r mount_target; do
    decode_mount_target "$mount_target"
    mount_target=$REPLY
    if [[ "$mount_target" != "$folder" ]] && is_within "$mount_target" "$folder"; then
        mount_targets+=("$mount_target")
    fi
done <<< "$mount_list"
mount_prune_args=()
for mount_target in "${mount_targets[@]}"; do
    mount_prune_args+=( -path "$mount_target" -prune -o )
done

scan_errors=$(mktemp)
ownership_manifest=$(mktemp)
permission_manifest=$(mktemp)
special_manifest=$(mktemp)
entry_manifest=$(mktemp)
symlink_manifest=$(mktemp)
progress_file=$(mktemp)
operation_log=$(mktemp)
total=0
changes=0
permission_changes=0
special_modes=0
scan_failed=false
scan_required=true
if $fast && ! $dry_run; then
    scan_required=false
fi

if $scan_required; then
    find_args=( "$folder" -xdev "${mount_prune_args[@]}" )
    if $ownership; then
        find_args+=( \( \( ! -uid "$uid" -o ! -gid "$gid" \) -fprint0 "$ownership_manifest" \) , )
    fi
    if $fix_permissions; then
        find_args+=( \( ! -type l \( \( -type d ! -perm -0700 \) -o \( ! -type d \( ! -perm -0600 -o \( -perm /0111 ! -perm -0100 \) \) \) \) -fprint0 "$permission_manifest" \) , )
    fi
    find_args+=( \( -perm /06000 -fprintf "$special_manifest" x \) , \( -type l -fprintf "$symlink_manifest" x \) , -fprintf "$entry_manifest" x )
    scan_count_file=$entry_manifest
    if ! run_monitored 'Scanning: filesystem boundaries and preview; total unknown.' "$scan_errors" find "${find_args[@]}"; then
        if $was_cancelled; then
            show_error 'Scanning was cancelled. No changes were made.'
            exit 130
        fi
        scan_failed=true
    fi
    scan_count_file=''
    total=$(wc -c < "$entry_manifest")
    changes=$(tr -cd '\0' < "$ownership_manifest" | wc -c)
    permission_changes=$(tr -cd '\0' < "$permission_manifest" | wc -c)
    special_modes=$(wc -c < "$special_manifest")
    symlink_count=$(wc -c < "$symlink_manifest")
else
    symlink_count=0
fi

if $dry_run && { $scan_failed || [[ -s "$scan_errors" ]]; }; then
    if ! select_privilege; then
        show_error 'An accurate dry-run preview requires permission to inspect inaccessible entries.'
        exit 1
    fi
    : > "$ownership_manifest"
    : > "$permission_manifest"
    : > "$special_manifest"
    : > "$entry_manifest"
    : > "$symlink_manifest"
    : > "$scan_errors"
    scan_failed=false
    scan_count_file=$entry_manifest
    if ! run_monitored 'Completing read-only preview with elevated access; total unknown.' "$scan_errors" \
        "${privilege[@]}" /usr/bin/find "${find_args[@]}"; then
        show_error "Could not complete the dry-run preview:${nl}$(tail -n 8 "$scan_errors")"
        exit 1
    fi
    scan_count_file=''
    total=$(wc -c < "$entry_manifest")
    changes=$(tr -cd '\0' < "$ownership_manifest" | wc -c)
    permission_changes=$(tr -cd '\0' < "$permission_manifest" | wc -c)
    special_modes=$(wc -c < "$special_manifest")
    symlink_count=$(wc -c < "$symlink_manifest")
fi

scan_note=''
if $scan_failed || [[ -s "$scan_errors" ]]; then
    scan_note=$'\nWARNING: Some entries could not be inspected without privileges. Counts are partial; the privileged operation will rescan them.'
    if [[ -z "$sensitive_reason" ]]; then
        sensitive_reason='The unprivileged preview could not inspect every entry, so the complete impact is unknown.'
    fi
fi

special_note=''
if (( special_modes > 0 )) && $ownership; then
    special_note="${nl}WARNING: $special_modes inspected entries have setuid/setgid bits. Ownership changes may clear these security-sensitive bits."
elif ! $scan_required && $ownership; then
    special_note="${nl}WARNING: Ownership changes may clear setuid/setgid bits."
fi

sample_note=''
if (( changes > 0 )); then
    samples=''
    while IFS= read -r -d '' sample_path; do
        printf -v quoted_path '%q' "$sample_path"
        samples+="  $quoted_path${nl}"
    done < <(head -z -n 8 -- "$ownership_manifest")
    sample_note=$'\n\nSample entries whose ownership would change:\n'"$samples"
fi

if $scan_required; then
    printf -v preview '%s\n\n%s\n%s\n%s\n%s\n%s\n%s%s%s' \
        "Target: $folder" \
        "New owner/group: $user:$group ($uid:$gid)" \
        "Entries inspected (nested mount points excluded): $total" \
        "Entries with ownership changes: $changes" \
        "Entries needing u+rwX: $permission_changes" \
        "Skipped entries: ${#mount_targets[@]} nested mount points and $symlink_count symlinks (permission changes)." \
        'Existing group/other mode bits and ACL entries are preserved where possible; chmod may change effective ACL permissions. File contents are never changed.' \
        "$scan_note" "$special_note" "$sample_note"
else
    printf -v preview '%s\n\n%s\n%s\n%s\n%s%s' \
        "Target: $folder" \
        "New owner/group: $user:$group ($uid:$gid)" \
        'Detailed preview: skipped (--fast); counts will be reported after the operation.' \
        "Nested mount points excluded: ${#mount_targets[@]}; symlink targets are never followed." \
        'Permission correction may alter effective ACL permissions and ownership changes may clear setuid/setgid bits.' \
        "$special_note" "$scan_note"
fi

if $dry_run; then
    end_ns=$(date +%s%N)
    elapsed_ms=$(((end_ns - start_ns) / 1000000))
    elapsed_seconds=$((elapsed_ms / 1000))
    elapsed_fraction=$((elapsed_ms % 1000))
    show_info "DRY RUN — no changes were made.${nl}${nl}$preview${nl}Errors: 0${nl}Elapsed: ${elapsed_seconds}.$(printf '%03d' "$elapsed_fraction") seconds${nl}Status: PREVIEW COMPLETE"
    exit 0
fi

if $scan_required && { $ownership || $fix_permissions; } && \
    (( changes == 0 && permission_changes == 0 )) && ! $scan_failed && [[ ! -s "$scan_errors" ]]; then
    end_ns=$(date +%s%N)
    elapsed_ms=$(((end_ns - start_ns) / 1000000))
    elapsed_seconds=$((elapsed_ms / 1000))
    elapsed_fraction=$((elapsed_ms % 1000))
    show_info "Directory: $folder${nl}Assigned owner/group: $user:$group ($uid:$gid)${nl}Ownership changes: 0${nl}Permission changes: 0${nl}Errors: 0${nl}Skipped entries: ${#mount_targets[@]} nested mount points; $symlink_count symlinks${nl}Elapsed: ${elapsed_seconds}.$(printf '%03d' "$elapsed_fraction") seconds${nl}Status: COMPLETED; nothing to change"
    exit 0
fi

operation_label=''
if $ownership; then operation_label='ownership'; fi
if $fix_permissions; then
    [[ -z "$operation_label" ]] || operation_label+=' and '
    operation_label+='owner access permissions'
fi
if [[ -z "$operation_label" ]]; then
    show_info "Directory: $folder${nl}Assigned owner/group: $user:$group ($uid:$gid)${nl}Ownership changes: 0${nl}Permission changes: 0${nl}Errors: 0${nl}Skipped entries: ${#mount_targets[@]} nested mount points${nl}Status: NO OPERATION SELECTED"
    exit 0
fi
warning="RECURSIVE ${operation_label^^} CHANGE${nl}${nl}$preview${nl}${nl}This operation does not make a backup.${nl}Cancelling an active operation may leave some entries already modified."
if [[ -n "$sensitive_reason" ]]; then
    if $ownership; then
        required_ack='RECURSIVE CHOWN'
    else
        required_ack='RECURSIVE PERMISSION CHANGE'
    fi
    warning+="${nl}${nl}HIGH-RISK LOCATION: $sensitive_reason${nl}${nl}To continue, type exactly: $required_ack"
    if $gui; then
        response=$(kdialog --inputbox "$warning" '' --title "$TITLE") || exit 0
    else
        printf '%s\n> ' "$warning" >&2
        IFS= read -r response || exit 0
    fi
    if [[ "$response" != "$required_ack" ]]; then
        show_error 'Confirmation did not match. No changes were made.'
        exit 1
    fi
else
    if $gui; then
        kdialog --warningyesno "$warning${nl}${nl}Continue?" \
            --title "$TITLE" --yes-label 'Apply Changes' --no-label 'Cancel' || exit 0
    else
        printf '%s\n\nContinue? [y/N] ' "$warning" >&2
        IFS= read -r response || exit 0
        [[ "$response" == [yY] || "$response" == [yY][eE][sS] ]] || exit 0
    fi
fi

if ! select_privilege; then
    exit 1
fi

if $scan_required && ! $scan_failed && [[ ! -s "$scan_errors" ]]; then
    strategy=manifest
else
    strategy=find
fi
worker_ownership_list=$(mktemp)
worker_permission_list=$(mktemp)

worker_code=''
IFS= read -r -d '' worker_code <<'WORKER' || true
set -o errexit -o nounset -o pipefail
ownership_enabled=$1
permissions_enabled=$2
uid=$3
gid=$4
owner_group=$5
ownership_list=$6
permission_list=$7
progress_file=$8
target=$9
strategy=${10}
ownership_candidates=${11}
permission_candidates=${12}
shift 12
mount_targets=( "$@" )

owner_batch='
batch_count=$(( $# - 2 ))
/usr/bin/chown -h -- "$1" "${@:3}" || exit $?
printf "O %d\\n" "$batch_count" >> "$2"
'
permission_batch='
batch_count=$(( $# - 2 ))
/usr/bin/chmod --no-dereference u+rwX -- "${@:3}" || exit $?
printf "P %d\\n" "$batch_count" >> "$2"
'

if [[ "$strategy" == manifest ]]; then
    if [[ "$ownership_enabled" == true ]]; then
        /usr/bin/xargs -0 -r /usr/bin/bash -c "$owner_batch" _ "$owner_group" "$progress_file" < "$ownership_list"
    fi
    if [[ "$permissions_enabled" == true ]]; then
        /usr/bin/xargs -0 -r /usr/bin/bash -c "$permission_batch" _ "$owner_group" "$progress_file" < "$permission_list"
    fi
    exit 0
fi

mount_prune_args=()
for mount_target in "${mount_targets[@]}"; do
    mount_prune_args+=( -path "$mount_target" -prune -o )
done
find_args=( "$target" -xdev "${mount_prune_args[@]}" )
if [[ "$ownership_enabled" == true ]]; then
    /usr/bin/find "${find_args[@]}" \( ! -uid "$uid" -o ! -gid "$gid" \) \
        -fprint0 "$ownership_candidates"
    /usr/bin/xargs -0 -r /usr/bin/bash -c "$owner_batch" _ "$owner_group" "$progress_file" \
        < "$ownership_candidates"
fi
if [[ "$permissions_enabled" == true ]]; then
    /usr/bin/find "${find_args[@]}" ! -type l \
        \( \( -type d ! -perm -0700 \) -o \
           \( ! -type d \( ! -perm -0600 -o \( -perm /0111 ! -perm -0100 \) \) \) \) \
        -fprint0 "$permission_candidates"
    /usr/bin/xargs -0 -r /usr/bin/bash -c "$permission_batch" _ "$owner_group" "$progress_file" \
        < "$permission_candidates"
fi
WORKER

if [[ "$strategy" == find ]]; then
    scan_errors_count=$(wc -l < "$scan_errors")
else
    scan_errors_count=0
fi

if run_monitored 'Applying selected changes; total unknown.' "$operation_log" \
    "${privilege[@]}" /usr/bin/bash -c "$worker_code" take-ownership-worker \
    "$ownership" "$fix_permissions" "$uid" "$gid" "$uid:$gid" \
    "$ownership_manifest" "$permission_manifest" "$progress_file" "$folder" \
    "$strategy" "$worker_ownership_list" "$worker_permission_list" "${mount_targets[@]}"; then
    operation_status=0
else
    operation_status=$?
fi

if [[ -s "$progress_file" ]]; then
    read -r ownership_done permission_done < <(
        awk '$1 == "O" { owner += $2 } $1 == "P" { perms += $2 } END { printf "%d %d\\n", owner, perms }' "$progress_file"
    )
else
    ownership_done=0
    permission_done=0
fi
operation_error_count=$(wc -l < "$operation_log")
error_count=$((scan_errors_count + operation_error_count))
if (( operation_status != 0 && error_count == 0 )) && ! $was_cancelled; then
    error_count=1
fi
end_ns=$(date +%s%N)
elapsed_ms=$(((end_ns - start_ns) / 1000000))
elapsed_seconds=$((elapsed_ms / 1000))
elapsed_fraction=$((elapsed_ms % 1000))

if $was_cancelled; then
    final_status='CANCELLED; changes may be partial'
    cancellation_note="${nl}Cancelling an active operation may leave some entries already modified."
elif (( operation_status != 0 )); then
    final_status='FAILED; one or more required operations did not complete'
    cancellation_note=''
else
    final_status='COMPLETED'
    cancellation_note=''
fi

error_detail=''
if (( error_count > 0 )); then
    error_detail="${nl}Recent error output:${nl}$(tail -n 8 "$operation_log" "$scan_errors" 2>/dev/null)"
fi
if $scan_required; then
    skipped_symlinks="$symlink_count symlinks excluded from permissions"
else
    skipped_symlinks='symlink count unavailable in fast mode'
fi
summary="Directory: $folder${nl}Assigned owner/group: $user:$group ($uid:$gid)${nl}Ownership changes: $ownership_done${nl}Permission changes: $permission_done${nl}Errors: $error_count${nl}Skipped entries: ${#mount_targets[@]} nested mount points; $skipped_symlinks${nl}Elapsed: ${elapsed_seconds}.$(printf '%03d' "$elapsed_fraction") seconds${nl}Status: $final_status${cancellation_note}${error_detail}"
show_info "$summary"

if (( operation_status != 0 )); then
    exit 1
fi
