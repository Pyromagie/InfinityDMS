#!/bin/sh
# Installs InfinityDesk and InfinityDMS together on an Arch-based system, or updates both:
#   sh -c "$(curl -fsSL https://raw.githubusercontent.com/Pyromagie/InfinityDMS/main/infinitydesk/setup.sh)"
# (not `curl ... | sh`: pacman's questions would then read the script instead of the keyboard).
# The sources go to ~/.local/src, or to $INFINITY_SRC. Run it again to update both.
set -eu

src=${INFINITY_SRC:-$HOME/.local/src}
# The DMS version this InfinityDMS is made from: the dms program must match it.
dms_version=2.0.0

if ! command -v pacman >/dev/null; then
    echo "This script needs an Arch-based system (pacman). Elsewhere, install DMS $dms_version"
    echo "from your distribution, then run install.sh of InfinityDesk and of InfinityDMS."
    exit 1
fi

# git fetches the sources; dms-shell brings the dms program and Quickshell.
missing=$(pacman -T git dms-shell || true)
# shellcheck disable=SC2086 # $missing: one word per package
if [ -n "$missing" ]; then
    echo "Installing:" $missing
    sudo pacman -S --needed $missing
fi

installed=$(dms version 2>/dev/null | sed -n 's/^dms v//p')
if [ "$installed" != "$dms_version" ]; then
    echo "Warning: dms is version ${installed:-unknown}, InfinityDMS is made for $dms_version."
    echo "Parts of the shell may not work until InfinityDMS catches up."
fi

# Clones github.com/Pyromagie/<name> into $src, or updates the clone there.
fetch() {
    if [ -d "$src/$1/.git" ]; then
        echo "Updating $src/$1..."
        git -C "$src/$1" pull --ff-only
    else
        mkdir -p "$src"
        git clone "https://github.com/Pyromagie/$1.git" "$src/$1"
    fi
}
fetch InfinityDesk
fetch InfinityDMS

# InfinityDesk first: InfinityDMS's service starts with its session.
"$src/InfinityDesk/install.sh"
"$src/InfinityDMS/infinitydesk/install.sh"
