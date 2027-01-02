#!/bin/bash
# shellcheck disable=SC2015
set -euo pipefail
# The bundle and durable copy use different helper directories.
HERE=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
helpers=$HERE/scripts
installer=$HERE/install.sh
if [[ $HERE == /data/tail-wake ]]; then helpers=$HERE/bootstrap; installer=$helpers/install.sh; fi
# shellcheck source=scripts/lib
source "$helpers/lib"
# shellcheck source=install.sh
source "$installer"
# shellcheck source=scripts/releases
source "$helpers/releases"
TXN=$STATE/transaction
BOOT=$ROOT/bootstrap
WORK=''
trap 'if [[ -n $WORK ]]; then rm -rf -- "$WORK"; fi' EXIT

# Print the maintenance commands and their accepted arguments.
usage() {
    printf '%s\n' \
      'install.sh [--bundle DIRECTORY] (--version vX.Y.Z | --channel stable --trust-key PUBLIC.pem)' \
      '           --confirm-tailnet-policy [--config FILE]' \
      'manage.sh update --version vX.Y.Z  (run from that verified, extracted bundle)' \
      'update --channel stable [--trust-key PUBLIC.pem] [--clear-failed]' \
      'check [--route IPV4_BROADCAST] | status | repair | rollback | uninstall [--purge]'
}
# Report invalid CLI usage and exit with status 2.
invalid() { usage >&2; exit 2; }
# Require directory $1 to be root-owned and not writable by other users.
secure_dir() {
    local mode
    [[ -d $1 && ! -L $1 && $(stat -c %u "$1") == 0 ]] || return 1
    mode=$(stat -c %a "$1") && [[ $mode =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 022) == 0 ))
}
# Validate and lock the durable state before mutating it.
lock_ops() {
    secure_dir "$ROOT" && secure_dir "$STATE" && secure_dir "$ROOT/releases" || { err 'missing or unsafe durable state'; return 1; }
    exec 9> "$STATE/ops.lock"
    flock -w 5 9 || { err 'another gateway operation is running'; return 1; }
}
# Read and validate the release tag stored in file $1.
read_disk_version() {
    local v
    read -r v < "$1" && version_ok "$v" && printf '%s\n' "$v"
}
# Verify that existing units and fragments belong to this installation.
check_units() {
    local unit path fragment drop candidate found link target
    for unit in "$MAIN" "$REPAIR" "$TIMER"; do
        path=$UNITS/$unit
        link=$UNITS/multi-user.target.wants/$unit
        if [[ $unit == "$TIMER" ]]; then link=$UNITS/timers.target.wants/$unit; fi
        if [[ -e $link || -L $link ]]; then
            target=$(readlink -- "$link") && [[ -f $STATE/unit-owner && ( $target == "$path" || $target == "../$unit" ) ]] ||
                { err "foreign enablement: $link"; return 1; }
        fi
        fragment=$(ctl show -p FragmentPath --value "$unit") && drop=$(ctl show -p DropInPaths --value "$unit") || return 1
        [[ ( -z $fragment || $fragment == "$path" ) && -z $drop ]] || { err "foreign unit fragment or drop-ins: $unit"; return 1; }
        if [[ -e $path || -L $path ]]; then
            [[ -f $STATE/unit-owner && -f $path && ! -L $path ]] || { err "foreign unit: $path"; return 1; }
            if [[ $unit != "$MAIN" ]]; then
                cmp -s "$path" "$BOOT/$unit" || { err "modified maintenance unit: $path"; return 1; }
            else
                found=no
                for candidate in "$ROOT/current/packaging/systemd/$MAIN" "$TXN/old-unit" "$TXN/new-unit"; do
                    if cmp -s "$path" "$candidate"; then found=yes; break; fi
                done
                [[ $found == yes ]] || { err "modified main unit: $path"; return 1; }
            fi
        fi
    done
}
# Check that systemd unit $1 is enabled for persistent startup.
enabled() { [[ $(ctl is-enabled "$1") == enabled ]]; }
# Reconcile owned unit files and enable them if needed.
units_ready() {
    local unit changed=no src
    check_units || return 1
    [[ -f $STATE/unit-owner ]] || return 1
    for unit in "$MAIN" "$REPAIR" "$TIMER"; do
        if [[ $unit == "$MAIN" ]]; then src=$ROOT/current/packaging/systemd/$unit; else src=$BOOT/$unit; fi
        if ! cmp -s "$src" "$UNITS/$unit"; then changed=yes; fi
    done
    if [[ $changed == yes ]]; then
        timeout 15 systemd-analyze verify "$ROOT/current/packaging/systemd/$MAIN" "$BOOT/$REPAIR" "$BOOT/$TIMER" || return 1
        atomic_file "$UNITS/$MAIN" 0644 "$ROOT/current/packaging/systemd/$MAIN" &&
            atomic_file "$UNITS/$REPAIR" 0644 "$BOOT/$REPAIR" &&
            atomic_file "$UNITS/$TIMER" 0644 "$BOOT/$TIMER" && ctl daemon-reload && check_units || return 1
    fi
    # The maintenance service starts the daemon; only maintenance is enabled.
    for unit in "$REPAIR" "$TIMER"; do
        if ! enabled "$unit"; then ctl enable "$unit" || return 1; fi
    done
    if ! ctl is-active --quiet "$TIMER"; then ctl start "$TIMER" || return 1; fi
}
# Install config $1, optionally checking binary $2, tag $3, and running state $4.
set_config() {
    local source=$1 binary=${2:-} version=${3:-} running=${4:-} tmp port
    tmp=$(mktemp "$ROOT/.hosts.XXXXXXXX") || return 1
    if ! { cp -- "$source" "$tmp" && chown "root:$IDENT" "$tmp" && chmod 0640 "$tmp" &&
        { [[ -z $binary ]] || { validate_binary "$binary" "$version" "$tmp" &&
            port=$(config_serve_port "$binary" "$tmp") && inspect_ports "$running" "$port"; }; } &&
        mv -fT -- "$tmp" "$ROOT/hosts.toml"; }; then
        rm -f -- "$tmp"; return 1
    fi
}
# Create and record a dedicated service user and group.
create_identity() {
    local gid uid shell
    if identity; then return; fi
    [[ ! -e $STATE/identity ]] && ! getent passwd "$IDENT" >/dev/null && ! getent group "$IDENT" >/dev/null || { err 'dedicated identity conflicts with existing account/group'; return 1; }
    shell=$(command -v nologin) || return 1
    groupadd --system "$IDENT" || return 1
    if ! useradd --system --gid "$IDENT" --home-dir /nonexistent --no-create-home --shell "$shell" --comment 'Tail Wake' "$IDENT"; then
        groupdel "$IDENT" || :; return 1
    fi
    uid=$(id -u "$IDENT") && gid=$(id -g "$IDENT") && write_state "$STATE/identity" "$uid $gid"
}
# Restore the recorded service account only if neither ID conflicts.
restore_identity() {
    local uid gid shell
    if identity; then return 0; fi
    # Firmware can remove the OS account database while leaving its numeric
    # ownership under /data. Restore only an exact, collision-free identity.
    [[ -f $STATE/identity ]] && read -r uid gid < "$STATE/identity" &&
        [[ $uid =~ ^[1-9][0-9]*$ && $gid =~ ^[1-9][0-9]*$ ]] || { err 'invalid dedicated identity record'; return 1; }
    if getent passwd "$IDENT" >/dev/null || getent group "$IDENT" >/dev/null ||
        getent passwd "$uid" >/dev/null || getent group "$gid" >/dev/null; then
        err 'dedicated identity drifted or its UID/GID was reused; resolve manually'; return 1
    fi
    shell=$(command -v nologin) || return 1
    groupadd --system --gid "$gid" "$IDENT" || return 1
    if ! useradd --system --uid "$uid" --gid "$IDENT" --home-dir /nonexistent --no-create-home --shell "$shell" --comment 'Tail Wake' "$IDENT"; then
        groupdel "$IDENT" || :; return 1
    fi
    identity
}
# Install the durable helpers from $1; refresh remnants of an unactivated install.
bootstrap() {
    local src=$1 tmp file refresh=no
    if [[ ! -e $STATE/approved && ! -e $TXN && ! -L $ROOT/current ]]; then refresh=yes; fi
    if [[ -d $BOOT ]]; then
        secure_dir "$BOOT" || return 1
        for file in lib releases serve "$REPAIR" "$TIMER"; do [[ -f $BOOT/$file && ! -L $BOOT/$file ]] || return 1; done
        if [[ $refresh == yes ]]; then
            atomic_file "$BOOT/serve" 0700 "$src/scripts/serve" &&
                atomic_file "$BOOT/lib" 0600 "$src/scripts/lib" &&
                atomic_file "$BOOT/install.sh" 0600 "$src/install.sh" &&
                atomic_file "$BOOT/releases" 0600 "$src/scripts/releases" &&
                atomic_file "$BOOT/$REPAIR" 0600 "$src/packaging/systemd/$REPAIR" &&
                atomic_file "$BOOT/$TIMER" 0600 "$src/packaging/systemd/$TIMER" || return 1
        fi
    else
        [[ ! -e $BOOT && ! -L $BOOT ]] || return 1
        tmp=$(mktemp -d "$ROOT/.bootstrap.XXXXXXXX") || return 1
        if ! { install -m 0700 "$src/scripts/serve" "$tmp" &&
            install -m 0600 "$src/install.sh" "$src/scripts/lib" "$src/scripts/releases" \
                "$src/packaging/systemd/$REPAIR" "$src/packaging/systemd/$TIMER" "$tmp" &&
            mv -T -- "$tmp" "$BOOT"; }; then rm -rf -- "$tmp"; return 1; fi
    fi
    if [[ -e $ROOT/manage.sh || -L $ROOT/manage.sh ]]; then
        [[ -f $ROOT/manage.sh && -x $ROOT/manage.sh && ! -L $ROOT/manage.sh ]] || return 1
        if [[ $refresh == no ]]; then return 0; fi
    fi
    atomic_file "$ROOT/manage.sh" 0700 "$src/manage.sh"
}
# Resolve the executable path for the running systemd main process.
main_executable() {
    local pid
    pid=$(ctl show -p MainPID --value "$MAIN") && [[ $pid =~ ^[1-9][0-9]*$ ]] && readlink -- "/proc/$pid/exe"
}
# Check that the running daemon uses the selected release binary.
main_matches_current() {
    local version executable
    version=$(pointer current) && [[ -n $version ]] && executable=$(main_executable) &&
        [[ $executable == "$ROOT/releases/$version/tail-wake" ]]
}
# Compare the operator config with the running process's startup snapshot.
active_config_matches() { cmp -s -- "$ROOT/hosts.toml" "$ROOT/active-hosts.toml"; }

# Check the running release, configuration and private Serve mapping.
private_ready() {
    local dns state port
    main_matches_current && active_config_matches && health && loopback_only &&
        port=$(config_serve_port "$ROOT/current/tail-wake" "$ROOT/active-hosts.toml") &&
        dns=$(tailscale_domain) && state=$(serve_state "$port" "$dns") && [[ $state == owned ]]
}
# Restart the daemon and verify its private endpoint.
restart_main() {
    ctl reset-failed "$MAIN" >/dev/null 2>&1 || :
    timeout 65 systemctl restart "$MAIN" && ctl is-active --quiet "$MAIN" && private_ready
}
# Require an existing owned frontend, if any, to remain on port $1.
check_port_change() {
    local frontend
    frontend=$(recorded_frontend) || return 1
    if [[ -n $frontend && ${frontend##*:} != "$1" ]]; then
        err 'Serve port changed; uninstall before installing on a different port'
    fi
}
# Check that Serve port $1 and optional DNS name $2 can be managed safely.
safe_serve_state() {
    local port=$1 state sockets
    check_port_change "$port" || return 1
    state=$(serve_state "$port" "${2:-}") || { err 'cannot read Serve/Funnel configuration'; return 1; }
    case $state in
        owned) ;;
        absent)
            sockets=$(listener_port "$port") && [[ -z $sockets ]] || { err "kernel listener already on :$port"; return 1; } ;;
        *) err 'foreign or ambiguous Serve/Funnel mapping for this service'; return 1 ;;
    esac
    printf '%s\n' "$state"
}
# Check listener state $1 and ownership of configured HTTPS port $2.
inspect_ports() {
    local running=$1 port=$2 dns state sockets
    dns=$(tailscale_domain) || { err 'Tailscale login, MagicDNS or tailnet HTTPS unavailable'; return 1; }
    state=$(safe_serve_state "$port" "$dns") || return 1
    if [[ $running == yes ]]; then
        [[ $state == owned ]] && loopback_only && health || { err 'loopback listener, readiness or private Serve mapping has drifted'; return 1; }
    elif [[ $running == no ]]; then
        sockets=$(listener_port 8787) && [[ -z $sockets ]] || { err 'listener already on :8787'; return 1; }
    else
        # For reconciliation of a running service, its mapping may be missing.
        loopback_only || { err 'unexpected listener on :8787'; return 1; }
    fi
    printf 'Tailscale: %s; Serve :%s: %s\n' "$dns" "$port" "$state"
}

# Journal current version $1, candidate $2, and previous version $3 for rollback.
# Save both unit versions, configuration, and policy before activation.
begin_txn() {
    local old=$1 new=$2 prev=$3 tmp
    tmp=$(mktemp -d "$STATE/.txn.XXXXXXXX") || return 1
    # Snapshot both releases before making the transaction visible.
    if ! {
        printf '%s\n' "$old" > "$tmp/old" && printf '%s\n' "$prev" > "$tmp/previous" &&
        cp -- "$ROOT/releases/$new/packaging/systemd/$MAIN" "$tmp/new-unit" &&
        cp -- "$ROOT/hosts.toml" "$tmp/old-config" &&
        { [[ -z $old ]] || cp -- "$ROOT/releases/$old/packaging/systemd/$MAIN" "$tmp/old-unit"; } &&
        { [[ ! -f $STATE/previous-config ]] || cp -- "$STATE/previous-config" "$tmp/previous-config"; } &&
        { [[ ! -f $STATE/policy ]] || cp -- "$STATE/policy" "$tmp/policy"; } &&
        mv -T -- "$tmp" "$TXN";
    }; then rm -rf -- "$tmp"; return 1; fi
}
# Retire the transaction atomically before deleting its saved data.
finish_txn() {
    local done=$STATE/.completed-transaction
    rm -rf -- "$done" && mv -T -- "$TXN" "$done" || return 1
    rm -rf -- "$done" || note "could not clean up $done"
}
# Disable and remove only units belonging to this installation.
remove_units() {
    check_units || return 1
    local unit link
    if ctl is-active --quiet "$TIMER"; then ctl stop "$TIMER" || return 1; fi
    for unit in "$REPAIR" "$TIMER"; do
        link=$UNITS/multi-user.target.wants/$unit
        if [[ $unit == "$TIMER" ]]; then link=$UNITS/timers.target.wants/$unit; fi
        if [[ -f $UNITS/$unit || -L $link ]] || enabled "$unit"; then
            ctl disable "$unit" || return 1
        fi
    done
    rm -f -- "$UNITS/$MAIN" "$UNITS/$REPAIR" "$UNITS/$TIMER" && ctl daemon-reload
}
# Restore an interrupted activation; mode $1 controls whether to restart now.
recover() {
    local mode=$1 old prev
    [[ -d $TXN ]] || return 0
    read -r old < "$TXN/old" && read -r prev < "$TXN/previous" || return 1
    note "restoring ${old:-pre-install state} after incomplete activation"
    check_units && set_config "$TXN/old-config" && link_version current "$old" && link_version previous "$prev" || return 1
    if [[ -f $TXN/previous-config ]]; then atomic_file "$STATE/previous-config" 0600 "$TXN/previous-config" || return 1
    else rm -f -- "$STATE/previous-config" || return 1; fi
    if [[ -f $TXN/policy ]]; then atomic_file "$STATE/policy" 0600 "$TXN/policy" || return 1
    else rm -f -- "$STATE/policy" || return 1; fi
    if [[ -n $old ]]; then
        units_ready || return 1
        if [[ $mode == restart ]]; then
            # Restore the selected files even if the underlying outage also prevents the old service starting.
            restart_main || note 'previous release restored, but not ready; inspect the journal'
        fi
    else
        if [[ $mode == restart ]] && { [[ -f $UNITS/$MAIN ]] || ctl is-active --quiet "$MAIN"; }; then ctl stop "$MAIN" || return 1; fi
        if [[ -f $STATE/serve-owner || -f $STATE/serve-pending ]]; then "$BOOT/serve" remove || return 1; fi
        remove_units || return 1
    fi
    finish_txn
}
# Activate version $1 with policy $2 and optional config snapshot $3.
activate() {
    local new=$1 policy=$2 restore_config=${3:-} old prev port binary=$ROOT/releases/$1/tail-wake
    old=$(pointer current) && prev=$(pointer previous) && check_units || return 1
    if [[ -n $restore_config ]]; then
        # The snapshot is root-private. Expose a temporary read-only copy to the service user for validation.
        local validation_file
        validation_file=$(mktemp "$ROOT/.validate.XXXXXXXX") || return 1
        if ! { cp -- "$restore_config" "$validation_file" && chown "root:$IDENT" "$validation_file" && chmod 0640 "$validation_file" &&
            validate_binary "$binary" "$new" "$validation_file" && port=$(config_serve_port "$binary" "$validation_file"); }; then
            rm -f -- "$validation_file"
            return 1
        fi
        rm -f -- "$validation_file" || return 1
    else
        validate_binary "$binary" "$new" "$ROOT/hosts.toml" && port=$(config_serve_port "$binary" "$ROOT/hosts.toml") || return 1
    fi
    safe_serve_state "$port" >/dev/null || return 1
    # Reconcile an unchanged release without replacing its rollback snapshot.
    if [[ $old == "$new" && -z $restore_config ]]; then
        units_ready && { { ctl is-active --quiet "$MAIN" && private_ready; } || restart_main; } && write_state "$STATE/policy" "$policy"
        return
    fi
    # Journal activation so a failed restart can restore state.
    begin_txn "$old" "$new" "$prev" || return 1
    if { [[ -z $restore_config ]] || set_config "$restore_config"; } &&
        link_version current "$new" && units_ready && restart_main &&
        { [[ -z $old ]] || { atomic_file "$STATE/previous-config" 0600 "$TXN/old-config" && link_version previous "$old"; }; } &&
        write_state "$STATE/policy" "$policy" && finish_txn; then
        note "active: $new ($policy)"
    else
        recover restart || note 'recovery incomplete; transaction retained for repair'
        err "activation failed: $new"
    fi
}

# Check the signed channel and activate an approved newer release.
run_channel() {
    local current highest='' prior_hash='' failed='' recorded
    trust_key '' || return 1
    current=$(pointer current) && [[ -n $current ]] || return 1
    BASE=$REPO
    if [[ -f $STATE/test-release-base ]]; then
        read -r BASE < "$STATE/test-release-base" && [[ $BASE =~ ^file:///[A-Za-z0-9_./-]+$ ]] || return 1
    fi
    WORK=$(mktemp -d "$STATE/.fetch.XXXXXXXX") || return 1
    read_manifest "$WORK" "$ROOT/channel-public.pem" || return 1
    # Refuse older versions and changed digests for known versions.
    if [[ -f $STATE/highest ]]; then
        read -r highest prior_hash < "$STATE/highest" && version_ok "$highest" && [[ $prior_hash =~ ^[0-9a-f]{64}$ ]] || return 1
        if newer "$highest" "$CANDIDATE" || [[ $highest == "$CANDIDATE" && $prior_hash != "$DIGEST" ]]; then
            err 'stale or equivocated channel manifest'; return 1
        fi
    fi
    if newer "$current" "$CANDIDATE"; then err 'channel is older than the installed version'; return 1; fi
    write_state "$STATE/highest" "$CANDIDATE $DIGEST" || return 1
    if [[ $CANDIDATE == "$current" ]]; then note "channel already at $current"; return 0; fi
    if [[ -f $STATE/failed ]]; then failed=$(read_disk_version "$STATE/failed") || return 1; fi
    if [[ $failed == "$CANDIDATE" ]]; then err "$failed is blocked after a failed attempt; use --clear-failed to retry"; return 1; fi
    # Record before fetching/activation so interrupted or failed candidates do not loop at boot.
    recorded=$CANDIDATE
    write_state "$STATE/failed" "$recorded" && unpack_artifact "$WORK" &&
        stage_bundle "$WORK/unpacked/$(asset_name "$recorded")" "$recorded" && activate "$recorded" channel:stable || return 1
    rm -f -- "$STATE/failed"
}

# Verify that broadcast address $1 has a directly attached route.
route_check() {
    local route
    [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { err 'expected an IPv4 broadcast address'; return 1; }
    route=$(timeout 3 ip -4 route get "$1") || return 1
    [[ $route == "broadcast $1 dev "* && $route != *' via '* ]] || { err 'no directly attached broadcast route'; return 1; }
    printf '%s\n' "$route"
}
# Inspect install health and, with --route ADDRESS, its broadcast route.
do_check() {
    local current policy port dns
    if [[ $# != 0 ]]; then [[ $# == 2 && $1 == --route ]] || invalid; route_check "$2" || return 1; fi
    check_units || return 1
    if [[ -f $STATE/approved ]]; then
        [[ ! -e $TXN ]] && identity || { err 'identity drift or interrupted activation'; return 1; }
        current=$(pointer current) && [[ -n $current ]] && validate_binary "$ROOT/current/tail-wake" "$current" "$ROOT/hosts.toml" || return 1
        read -r policy < "$STATE/policy" || return 1
        case $policy in
            channel:stable) trust_key '' || return 1 ;;
            "pin:$current") ;;
            *) err 'invalid version policy'; return 1 ;;
        esac
        [[ -f $UNITS/$MAIN && -f $UNITS/$REPAIR && -f $UNITS/$TIMER ]] && enabled "$REPAIR" && enabled "$TIMER" &&
            ctl is-active --quiet "$MAIN" && ctl is-active --quiet "$TIMER" || { err 'one or more owned units are missing, disabled or not running'; return 1; }
        main_matches_current || { err 'running executable does not match the selected release'; return 1; }
        active_config_matches || { err 'active configuration differs from hosts.toml; run manage.sh repair'; return 1; }
        port=$(config_serve_port "$ROOT/current/tail-wake" "$ROOT/hosts.toml") && inspect_ports yes "$port" || return 1
    else
        dns=$(tailscale_domain) || { err 'Tailscale login, MagicDNS or tailnet HTTPS unavailable'; return 1; }
        printf 'Tailscale: %s; Serve port will be checked at install\n' "$dns"
    fi
    timeout 3 ip -4 route show scope link
}
# Resolve the owned HTTPS port for inspection and removal.
managed_port() {
    local frontend
    frontend=$(recorded_frontend) || return 1
    if [[ -n $frontend ]]; then
        printf '%s\n' "${frontend##*:}"
    elif [[ -x $ROOT/current/tail-wake ]]; then
        config_serve_port "$ROOT/current/tail-wake" "$ROOT/hosts.toml"
    else
        printf '%s\n' "$DEFAULT_SERVE_PORT"
    fi
}
# Report the selected release, systemd state, and recent logs.
do_status() {
    local installed previous policy executable running dns state port
    installed=$(pointer current) || installed=invalid
    previous=$(pointer previous) || previous=invalid
    policy=none
    if [[ -f $STATE/policy ]]; then read -r policy < "$STATE/policy"; fi
    printf 'Policy: %s\nSelected: %s\nPrevious: %s\n' "$policy" "${installed:-none}" "${previous:-none}"
    [[ ! -f $STATE/highest ]] || printf 'Highest authenticated: %s\n' "$(<"$STATE/highest")"
    [[ ! -f $STATE/failed ]] || printf 'Failed candidate: %s\n' "$(<"$STATE/failed")"
    [[ ! -d $TXN ]] || printf 'Activation recovery pending\n'
    executable=$(main_executable) || executable=unavailable
    running=unknown
    if [[ $executable == "$ROOT"/releases/*/tail-wake ]]; then
        running=${executable%/tail-wake}; running=${running##*/}
    fi
    printf 'Running version: %s\nRunning executable: %s\n' "$running" "$executable"
    ctl show -p LoadState -p ActiveState -p UnitFileState "$MAIN" "$REPAIR" "$TIMER" || :
    printf 'Loopback listeners on :8787:\n'; listener_port 8787 || :
    if health; then printf 'Loopback health: ready\n'; else printf 'Loopback health: unavailable\n'; fi
    dns=$(tailscale_domain) || dns=unavailable
    port=$(managed_port) || port=unknown
    state=$(serve_state "$port" "$dns") || state=unknown
    printf 'Tailscale: %s; Serve :%s: %s\n' "$dns" "$port" "$state"
    timeout 5 journalctl --no-pager -n 15 -u "$MAIN" -u "$REPAIR" -u "$TIMER" || :
}

# Parse the command before checking gateway and release prerequisites.
if [[ ${1:-} == --help ]]; then usage; exit 0; fi
root_only
command=${1:-}; [[ $# -gt 0 ]] || invalid; shift
src=''
case $command in
    install|update)
        if [[ ${1:-} == --bundle-root ]]; then
            [[ $# -ge 2 ]] || invalid; src=$2; shift 2
        elif [[ $HERE != "$ROOT" && -x $HERE/tail-wake ]]; then
            src=$HERE
        fi ;;
esac
preflight
case $command in
    check) do_check "$@"; exit ;;
    status) [[ $# == 0 ]] || invalid; do_status; exit ;;
esac

# Validate and enroll a verified bundle before enabling services.
if [[ $command == install ]]; then
    selection='' version='' key='' config='' approval=no test_base=''
    while (( $# )); do
        case $1 in
            --version) [[ $# -ge 2 && -z $selection ]] && version_ok "$2" || invalid; selection=pin version=$2; shift 2 ;;
            --channel) [[ $# -ge 2 && -z $selection && $2 == stable ]] || invalid; selection=channel; shift 2 ;;
            --trust-key) [[ $# -ge 2 && -z $key && -n $2 ]] || invalid; key=$2; shift 2 ;;
            --config) [[ $# -ge 2 && -z $config && -n $2 ]] || invalid; config=$2; shift 2 ;;
            --confirm-tailnet-policy) approval=yes; shift ;;
            --test-release-base) [[ $# -ge 2 && -z $test_base && $2 =~ ^file:///[A-Za-z0-9_./-]+$ ]] || invalid; test_base=${2%/}; shift 2 ;;
            *) invalid ;;
        esac
    done
    [[ $approval == yes && -n $selection ]] || invalid
    bundle_layout "$src" || { err 'run install from a verified extracted release bundle'; exit 1; }
    if [[ $selection == channel ]]; then
        [[ $src == */tail-wake-*-$TARGET ]] || { err 'keep the extracted release directory name for channel installation'; exit 1; }
        version=${src##*/tail-wake-}; version=${version%-"$TARGET"}; version_ok "$version" || invalid
        [[ -n $key ]] || invalid
        channel_tools
    fi
    if [[ ! -e $ROOT && ! -L $ROOT ]]; then install -d -m 0755 "$ROOT"; fi
    secure_dir "$ROOT" || { err "unsafe $ROOT"; exit 1; }
    for dir in "$STATE" "$ROOT/releases"; do
        if [[ ! -e $dir && ! -L $dir ]]; then mkdir -m "$([[ $dir == "$STATE" ]] && printf 0700 || printf 0755)" -- "$dir"; fi
    done
    lock_ops
    check_units
    recover restart
    current=$(pointer current)
    if [[ -f $STATE/approved && -n $current && $current != "$version" ]]; then err 'use update --version from the verified target bundle or rollback'; exit 1; fi
    running=no
    if ctl is-active --quiet "$MAIN"; then
        [[ -f $STATE/unit-owner && -n $current ]] || { err 'an unowned main unit is active'; exit 1; }
        running=reconcile
    fi
    if [[ $selection == channel || -n $key ]]; then trust_key "$key"; fi
    if [[ -n $test_base ]]; then
        if [[ -f $STATE/test-release-base ]]; then [[ $(<"$STATE/test-release-base") == "$test_base" ]] || invalid
        else write_state "$STATE/test-release-base" "$test_base"; fi
    fi
    create_identity
    stage_bundle "$src" "$version"
    if [[ -e $ROOT/hosts.toml || -L $ROOT/hosts.toml ]]; then
        [[ -f $ROOT/hosts.toml && ! -L $ROOT/hosts.toml ]] || { err 'unsafe hosts.toml'; exit 1; }
        [[ -z $config ]] || cmp -s "$config" "$ROOT/hosts.toml" || { err 'will not overwrite existing hosts.toml'; exit 1; }
        config=$ROOT/hosts.toml
    else
        [[ -n $config && -f $config ]] || { err 'provide --config FILE or pre-place /data/tail-wake/hosts.toml'; exit 1; }
    fi
    set_config "$config" "$ROOT/releases/$version/tail-wake" "$version" "$running"
    bootstrap "$src"
    write_state "$STATE/unit-owner" yes
    write_state "$STATE/approved" yes
    policy=pin:$version
    if [[ $selection == channel ]]; then policy=channel:stable; fi
    # After initial validation or a partially failed install, the same bundle can be retried.
    activate "$version" "$policy"
    exit
fi

lock_ops
[[ -f $STATE/approved && -f $STATE/unit-owner ]] || { err 'not installed'; exit 1; }
case $command in
    repair|on-boot) restore_identity ;;
    *) identity || { err 'dedicated identity drifted; inspect before running repair'; exit 1; } ;;
esac
case $command in
    repair|on-boot)
        [[ $# == 0 ]] || invalid
        recover restart
        current=$(pointer current); [[ -n $current ]] || { err 'no installed release to repair'; exit 1; }
        validate_binary "$ROOT/current/tail-wake" "$current" "$ROOT/hosts.toml"
        port=$(config_serve_port "$ROOT/current/tail-wake" "$ROOT/hosts.toml")
        check_port_change "$port"
        units_ready
        if ! { ctl is-active --quiet "$MAIN" && private_ready; }; then restart_main; fi
        # Manual repair never downloads; only scheduled maintenance follows a channel.
        if [[ $command == on-boot && $(<"$STATE/policy") == channel:stable ]]; then
            if ! run_channel; then
                note 'channel check failed; keeping installed release'
                private_ready || exit 1
            fi
        fi
        ;;
    update)
        recover restart
        case ${1:-} in
            --version)
                [[ $# == 2 && -n $src ]] && version_ok "$2" || invalid
                stage_bundle "$src" "$2"
                activate "$2" "pin:$2"
                ;;
            --channel)
                [[ $# -ge 2 && $2 == stable ]] || invalid; shift 2
                key='' clear=no
                while (( $# )); do
                    case $1 in
                        --trust-key) [[ $# -ge 2 && -z $key && -n $2 ]] || invalid; key=$2; shift 2 ;;
                        --clear-failed) clear=yes; shift ;;
                        *) invalid ;;
                    esac
                done
                trust_key "$key"
                write_state "$STATE/policy" channel:stable
                if [[ $clear == yes ]]; then rm -f -- "$STATE/failed"; fi
                run_channel
                ;;
            *) invalid ;;
        esac
        ;;
    rollback)
        [[ $# == 0 ]] || invalid
        recover restart
        prev=$(pointer previous)
        [[ -n $prev && -f $STATE/previous-config ]] || { err 'no previous release/config'; exit 1; }
        activate "$prev" "pin:$prev" "$STATE/previous-config"
        ;;
    uninstall)
        [[ $# == 0 || ( $# == 1 && $1 == --purge ) ]] || invalid
        purge=${1:-}
        check_units
        port=$(managed_port)
        state=$(serve_state "$port")
        [[ $state != conflict ]] || { err 'foreign Serve/Funnel mapping for this service; refusing uninstall'; exit 1; }
        if [[ -f $UNITS/$MAIN ]] || ctl is-active --quiet "$MAIN"; then ctl stop "$MAIN"; fi
        "$BOOT/serve" remove
        remove_units
        rm -f -- "$ROOT/active-hosts.toml"
        chown root:root "$ROOT/hosts.toml"; chmod 0600 "$ROOT/hosts.toml"
        userdel "$IDENT"
        if getent group "$IDENT" >/dev/null; then groupdel "$IDENT"; fi
        rm -f -- "$STATE/identity" "$STATE/approved" "$STATE/unit-owner"
        if [[ $purge == --purge ]]; then rm -rf --one-file-system -- "$ROOT"; fi
        note 'uninstalled; review/remove only the dedicated tailnet grant separately'
        ;;
    *) invalid ;;
esac
