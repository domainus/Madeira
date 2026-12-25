#!/usr/bin/env bash
# Choose which FEX repository Madeira is built from.
#
#   tools/select-fex.sh              show the current choice
#   tools/select-fex.sh domainus     this project's fork (the default)
#   tools/select-fex.sh willfaust    the original Madeira fork
#
# Points the FEX submodule at the newest commit of that repository's
# ios-port-2607 branch and stages the change. Builds and CI cache keys follow
# the committed pin, so commit the result to keep it. FEX-Emu/FEX is not a
# choice: it lacks the iOS port and does not build here.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

show() {
    echo "FEX: $(git config -f .gitmodules submodule.FEX.url) at $(git rev-parse --short=9 :FEX)"
}

case "${1:-}" in
    "") show; exit 0 ;;
    domainus|willfaust) url="https://github.com/$1/FEX.git" ;;
    *) echo "usage: tools/select-fex.sh [domainus|willfaust]" >&2; exit 2 ;;
esac

if [ -e FEX/.git ]; then
    # A build leaves build/fex-patches applied. Take them out, then refuse to
    # switch over any other local change.
    bash build/fex-patches/apply.sh --revert
    if [ -n "$(git -C FEX status --porcelain --untracked-files=no)" ]; then
        echo "FEX has local changes; commit or remove them first:" >&2
        git -C FEX status --short --untracked-files=no >&2
        exit 1
    fi
fi

git submodule set-url FEX "$url"
# Stage the new pin before the recursive step: that step checks out what is
# staged. --remote there would also move FEX's own submodules off their pins.
git submodule update --init --remote FEX
git add .gitmodules FEX
git submodule update --init --recursive FEX
show

# Madeira's own patches must fit the chosen source, or the build stops later.
bash build/fex-patches/apply.sh
bash build/fex-patches/apply.sh --revert
echo "Staged. Build with tools/build-ipa.sh; commit .gitmodules and FEX to keep this choice."
