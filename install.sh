#!/bin/bash
# Also sourced by manage.sh for release verification.
# shellcheck disable=SC2015

# Print the archive's top-level name for release tag $1.
asset_name() { printf 'tail-wake-%s-%s\n' "$1" "$TARGET"; }

# Print the files required in packed and unpacked releases.
bundle_files() {
    printf '%s\n' tail-wake README.md install.sh manage.sh scripts/lib scripts/serve scripts/releases \
        packaging/systemd/tail-wake.service packaging/systemd/tail-wake-repair.service \
        packaging/systemd/tail-wake-repair.timer
}

# Check directory $1 for required files and no special entries.
bundle_layout() {
    local src=$1 bad file
    [[ -d $src && ! -L $src && -d $src/examples ]] || return 1
    [[ -x $src/tail-wake && -x $src/install.sh && -x $src/manage.sh ]] || return 1
    while IFS= read -r file; do
        [[ -f $src/$file ]] || return 1
    done < <(bundle_files)
    bad=$(find "$src" ! -type f ! -type d -print -quit) && [[ -z $bad ]]
}

# Fetch URL $3 into file $4 within byte limit $1 and time limit $2.
fetch() {
    local limit=$1 max_time=$2 url=$3 dst=$4 protocol=https
    [[ $url != file:///* ]] || protocol='file'
    timeout "$((max_time + 2))" curl -q -fsSL --max-redirs 4 --proto "=$protocol" --proto-redir "=$protocol" \
        --connect-timeout 4 --max-time "$max_time" --max-filesize "$limit" -o "$dst" "$url" &&
        [[ $(stat -c %s "$dst") -le $limit ]]
}

# Fetch channel metadata into directory $1 and verify it with public PEM $2.
read_manifest() {
    local manifest=$1/channel-stable.txt key=$2 lines channel_base=$BASE/stable
    # The latest-release redirect locates but does not authorize the manifest.
    if [[ $BASE == "$REPO" ]]; then channel_base=${REPO%/download}/latest/download; fi
    fetch 512 7 "$channel_base/channel-stable.txt" "$manifest" &&
        fetch 16384 7 "$channel_base/channel-stable.txt.sig" "$manifest.sig" || { err 'channel manifest unavailable'; return 1; }
    # Authenticate the exact bytes before trusting any metadata.
    timeout 5 openssl dgst -sha256 -verify "$key" -signature "$manifest.sig" "$manifest" >/dev/null || { err 'invalid channel signature'; return 1; }
    mapfile -t lines < "$manifest"
    [[ ${#lines[@]} == 3 && ${lines[0]} == version=* && ${lines[1]} == "target=$TARGET" && ${lines[2]} =~ ^sha256=[0-9a-f]{64}$ ]] || { err 'invalid channel manifest format'; return 1; }
    CANDIDATE=${lines[0]#version=}
    DIGEST=${lines[2]#sha256=}
    version_ok "$CANDIDATE" && printf 'version=%s\ntarget=%s\nsha256=%s\n' "$CANDIDATE" "$TARGET" "$DIGEST" | cmp -s -- "$manifest" - || { err 'noncanonical channel manifest'; return 1; }
}

# Verify and unpack the authenticated candidate in private scratch directory $1.
unpack_artifact() {
    local dir=$1 top archive list types duplicates
    top=$(asset_name "$CANDIDATE") || return 1
    archive=$dir/$top.tar.gz list=$dir/list types=$dir/types
    fetch 67108864 25 "$BASE/$CANDIDATE/$top.tar.gz" "$archive" || { err 'release archive unavailable or too large'; return 1; }
    printf '%s  %s\n' "$DIGEST" "$archive" | sha256sum --check --status || { err 'release archive SHA256 mismatch'; return 1; }
    timeout 10 tar -tzf "$archive" --quoting-style=escape > "$list" &&
        timeout 10 tar -tvzf "$archive" --numeric-owner --quoting-style=escape > "$types" || return 1
    # Permit only unique, printable, relative paths and ordinary files/directories.
    awk -v top="$top" '
        NR>512 || length>512 {exit 1}
        { n=split($0,a,"/"); if (a[1]!=top) exit 1;
          for (i=2;i<=n;i++) if ((a[i]!="" || i!=n) && (a[i]!~/^[a-zA-Z0-9_.-]+$/ || a[i]=="." || a[i]=="..")) exit 1 }
        END {if (!NR) exit 1}
    ' "$list" && awk 'substr($0,1,1)!~/^[-d]$/ {exit 1}' "$types" || { err 'unsafe release archive members'; return 1; }
    duplicates=$(awk '{sub(/\/$/, ""); print}' "$list" | sort | uniq -d) && [[ -z $duplicates ]] || { err 'duplicate release archive members'; return 1; }
    # Match required types using GNU tar's C-locale filename column.
    bundle_files | awk -v root="$top/" '
        NR==FNR {required[root $0]=1; next}
        substr($0,1,1)=="-" {delete required[$6]}
        index($6,root "examples/")==1 || ($6==root "examples" && substr($0,1,1)=="d") {examples=1}
        END {exit (length(required)>0 || !examples)}
    ' - "$types" || { err 'incomplete release archive layout'; return 1; }
    mkdir -- "$dir/unpacked" || return 1
    (ulimit -f 65536; timeout 15 tar -xzf "$archive" -C "$dir/unpacked" --no-same-owner --no-same-permissions --delay-directory-restore) || return 1
    bundle_layout "$dir/unpacked/$top" || { err 'invalid bundle layout'; return 1; }
}

# Print the maintainer's public key; keep in sync with keys/channel-public.pem.
bootstrap_public_key() {
    cat <<'PEM'
-----BEGIN PUBLIC KEY-----
MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAljmTnNOSmJTKeSslr6Yo
RMDQen+mP3i/xP9mrMG8xvUf+cxzGl0zfodCHvuDFifqKwiE2lt5dxO1V+7i4JZo
3UafdbhFgSvfp8Tlr+zjotXe2pQWd9sYSipfP6BteYgEA80zyZ3joAsGahAL/O+Y
NNd97YJhoc9OHKnX3pvgmICBpQYwakebKQGrBwY7z9fk++RGHUTDv3K5VgKLHd2h
ZI7ic7W26Gq8V3olb3JkZO5weuhtQoGZ0/GP1fWaN+klwWczHQxv0IqUbRvQz/7C
jTq9GjPIsOdrS4Of4N3fM70fAnnFSfbrAtiSQ9NmIYic1Gf4EslUB93d/msITZXk
ktpVfwsTIqOFT5g09ZDhAhRmFzD4DFANgx5FvkAZfZ3ugHmjUi42V+JGW9YxV9Zz
Oh7SNmiSv8610syfI0qa4KbyP/xD6aOEuFIjulDv+1Tlz6Ty+nDRivTz/Z87AlLH
ivwzAyorBhTvsqjYMzZNKbPSNkPAlyaNrQ56683S4r45AgMBAAE=
-----END PUBLIC KEY-----
PEM
}

# Run when executed from a file or standard input, not when sourced.
[[ -z ${BASH_SOURCE[0]-} || ${BASH_SOURCE[0]} == "$0" ]] || return 0
set -euo pipefail

# Print a diagnostic ($*) and return failure.
err() { printf 'tail-wake: %s\n' "$*" >&2; return 1; }

# Check that release tag $1 is canonical and bounded.
version_ok() { [[ $1 =~ ^v(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$ ]]; }

# Print the entry point's verified-bundle and download options.
usage() {
    printf '%s\n' \
        'install.sh --download --confirm-tailnet-policy [--channel stable] [--config FILE] [--trust-key PUBLIC.pem]' \
        'When piped into bash, --download is implied. Default config: /root/hosts.toml (new installs).' \
        'install.sh [--bundle VERIFIED_DIRECTORY] (--version vX.Y.Z | --channel stable --trust-key PUBLIC.pem)' \
        '           --confirm-tailnet-policy [--config FILE]'
}

# Report invalid download options without contacting the release server.
invalid_download() { usage >&2; exit 2; }

# Check prerequisites for downloading; the bundle checks service prerequisites.
check_download_platform() {
    local tool mode opts
    [[ $EUID == 0 ]] || err 'run as root'
    for tool in uname getconf findmnt stat mktemp cat cp rm timeout openssl curl sha256sum tar cmp awk sort uniq mkdir find; do
        command -v "$tool" >/dev/null || err "missing prerequisite: $tool"
    done
    [[ $(uname -sm) == 'Linux aarch64' && $(getconf GNU_LIBC_VERSION) == 'glibc '* ]] || err 'requires Linux aarch64 with glibc'
    mode=$(stat -c %a /data)
    [[ -d /data && ! -L /data && $(stat -c %u /data) == 0 && $mode =~ ^[0-7]{3,4}$ ]] &&
        (( (8#$mode & 022) == 0 )) || err '/data must be root-owned and not group/other-writable'
    opts=$(findmnt -n -T /data -o OPTIONS)
    [[ ,$opts, != *,noexec,* && ,$opts, != *,ro,* ]] || err '/data must be writable and executable'
}

# Verify a stable release using the supplied install options, then hand it off.
download_install() {
    local key='' channel='' config='' approved=no
    # Reject incomplete or conflicting options before any network requests.
    while (( $# )); do
        case $1 in
            --channel) [[ $# -ge 2 && -z $channel && $2 == stable ]] || invalid_download; channel=$2; shift 2 ;;
            --trust-key) [[ $# -ge 2 && -z $key && -n $2 ]] || invalid_download; key=$2; shift 2 ;;
            --config) [[ $# -ge 2 && -z $config && -n $2 ]] || invalid_download; config=$2; shift 2 ;;
            --confirm-tailnet-policy) approved=yes; shift ;;
            *) invalid_download ;;
        esac
    done
    [[ $approved == yes ]] || invalid_download

    # Use fixed release and scratch paths, independent of caller settings.
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
    umask 077
    local root=/data/tail-wake TARGET=aarch64-unknown-linux-gnu
    local REPO=https://github.com/baxterjo/unifi-tail-wake/releases/download BASE CANDIDATE DIGEST
    BASE=$REPO
    check_download_platform
    if [[ -z $config && ! -e $root/hosts.toml && ! -L $root/hosts.toml ]]; then
        config=/root/hosts.toml
    fi
    [[ -z $config || -f $config ]] || err 'provide /root/hosts.toml or specify --config FILE'

    # Snapshot the public key so verification and enrollment agree.
    WORK=$(mktemp -d /data/.tail-wake-download.XXXXXXXX)
    trap 'rm -rf -- "$WORK"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    local installed_key=$root/channel-public.pem
    if [[ -e $installed_key || -L $installed_key ]]; then
        [[ -f $installed_key && ! -L $installed_key ]] || err 'unsafe installed trust key'
        if [[ -n $key ]]; then
            cmp -s -- "$key" "$installed_key" || err 'refusing to replace the installed trust key'
        fi
        key=$installed_key
    fi
    if [[ -n $key ]]; then
        [[ -f $key ]] && cp -- "$key" "$WORK/public.pem" || err 'expected a readable public PEM'
    else
        bootstrap_public_key > "$WORK/public.pem"
    fi
    timeout 5 openssl pkey -pubin -in "$WORK/public.pem" -noout </dev/null || err 'expected a readable public PEM'

    # Execute only the installer from the authenticated, validated bundle.
    read_manifest "$WORK" "$WORK/public.pem"
    unpack_artifact "$WORK"
    local args=(--channel stable --trust-key "$WORK/public.pem" --confirm-tailnet-policy)
    if [[ -n $config ]]; then args+=(--config "$config"); fi
    "$WORK/unpacked/$(asset_name "$CANDIDATE")/install.sh" "${args[@]}"
}

# Route options after script path $1 (empty on stdin).
install_main() {
    local entry=$1 bundle
    shift
    case ${1:-} in
        --download) shift; download_install "$@"; return ;;
        --help) usage; return ;;
        --bundle)
            [[ $# -ge 2 ]] || invalid_download
            bundle=$(cd -P -- "$2" && pwd)
            shift 2 ;;
        *)
            if [[ -z $entry ]]; then download_install "$@"; return; fi
            bundle=$(cd -P -- "$(dirname -- "$entry")" && pwd) ;;
    esac
    if [[ ${1:-} == --help ]]; then usage; return; fi
    if [[ ! -x $bundle/manage.sh || ! -x $bundle/tail-wake ]]; then
        err 'Unpack a verified release first; run its install.sh or pass --bundle DIRECTORY.'
    fi
    exec "$bundle/manage.sh" install --bundle-root "$bundle" "$@"
}

# Do not start installation until the last line has arrived.
install_main "${BASH_SOURCE[0]-}" "$@"
