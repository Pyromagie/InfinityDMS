#!/bin/sh
# Installs InfinityDMS for the current user: the UI goes to ~/.local/share/infinitydms and a user
# service starts it with every InfinityDesk session. Run it again after an update.
# The dms program itself comes from the distribution's DMS package (same version as this UI).
set -eu
cd "$(dirname "$0")/.."
[ -d .git ] && git submodule update --init
dest=$HOME/.local/share/infinitydms
rm -rf "$dest"
mkdir -p "$dest"
# -L: quickshell/DCommon is a link into the dux-qml-common submodule.
cp -rL quickshell/. "$dest"
install -Dm644 infinitydesk/infinitydms.service "$HOME/.config/systemd/user/infinitydms.service"
systemctl --user daemon-reload
systemctl --user enable infinitydms.service
echo "Installed. InfinityDMS starts with the next InfinityDesk session."
