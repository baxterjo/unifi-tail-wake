#!/bin/bash
set -euo pipefail

# Install from this verified release directory or a supplied bundle.
here=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
bundle=$here
if [[ ${1:-} == --bundle ]]; then
    [[ $# -ge 2 ]] || { echo 'usage: install.sh [--bundle VERIFIED_DIRECTORY] [install options]' >&2; exit 2; }
    bundle=$(cd -P -- "$2" && pwd)
    shift 2
fi
if [[ ${1:-} == --help ]]; then exec "$here/manage.sh" --help; fi
if [[ ! -x $bundle/manage.sh || ! -x $bundle/tail-wake ]]; then
    echo 'Unpack a verified release first; run its install.sh or pass --bundle DIRECTORY.' >&2
    exit 1
fi
exec "$bundle/manage.sh" install --bundle-root "$bundle" "$@"
