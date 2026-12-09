#!/bin/sh
# Update Moodle core + plugins + composer deps + database.
# Runs in the moodle-cli image (needs git, rsync, composer and the .env values).
#   docker compose run --rm --entrypoint moodle-update moodle-cli
#
# - Same branch  (MDLBRANCH unchanged)  -> latest weekly fixes (e.g. 5.3.1 -> 5.3.2)
# - New branch   (MDLVER/MDLBRANCH changed in .env) -> major upgrade (e.g. 5.3 -> 5.4)
set -e

MDLHOME="${MDLHOME:-/var/www/html}"
DATAROOT="/var/www/moodledata"
WORK_DIR="/tmp/moodle_update"
PLGREPO="https://github.com/${PLGSREPO}.git"

# Run PHP as www-data so caches/files in moodledata are not owned by root
as_www() {
    if [ "$(id -u)" = "0" ]; then runuser -u www-data -- "$@"; else "$@"; fi
}

cd "$MDLHOME"
git config --global --add safe.directory "$MDLHOME"

# If anything fails, leave maintenance mode ON (safer) and say how to turn it off
trap 'echo "❌ Update failed - site is still in maintenance mode. After fixing, run: php $MDLHOME/admin/cli/maintenance.php --disable"' EXIT

echo "🚧 Enabling Maintenance Mode..."
as_www php admin/cli/maintenance.php --enable

# 1. Core
CURRENT=$(git rev-parse --abbrev-ref HEAD)
TARGET_BRANCH="${MDLBRANCH:-$CURRENT}"
BEFORE=$(git rev-parse --short HEAD)

if [ "$CURRENT" != "$TARGET_BRANCH" ]; then
    echo "🔀 Switching core branch: $CURRENT -> $TARGET_BRANCH"
    git remote set-branches origin "$TARGET_BRANCH"
fi
echo "📥 Fetching Moodle core ($TARGET_BRANCH)..."
git fetch --depth=1 origin "$TARGET_BRANCH"
# reset (not pull): plugin files copied over core never block the update;
# untracked files (plugins, config.php, vendor/) are kept, plugins are re-applied below
git checkout -B "$TARGET_BRANCH" "origin/$TARGET_BRANCH" --force
echo "   core: $BEFORE -> $(git rev-parse --short HEAD)"

# 2. Plugins  (PLGSOURCE=release -> latest GitHub release .tar.xz, otherwise git branch)
if [ -n "$PLGSREPO" ]; then
    rm -rf "$WORK_DIR" && mkdir -p "$WORK_DIR/plugins"
    if [ "$PLGSOURCE" = "release" ]; then
        echo "📥 Fetching latest plugins release ($PLGSREPO)..."
        URL=$(curl -fsSL "https://api.github.com/repos/$PLGSREPO/releases/latest" \
            | grep -o '"browser_download_url": *"[^"]*\.tar\.xz"' | head -n 1 | cut -d '"' -f 4)
        [ -n "$URL" ] || { echo "❌ No .tar.xz asset in the latest release of $PLGSREPO"; exit 1; }
        echo "🔗 $URL"
        wget -q "$URL" -O "$WORK_DIR/plugins.tar.xz"
        tar -xJf "$WORK_DIR/plugins.tar.xz" -C "$WORK_DIR/plugins"
    else
        echo "📥 Fetching plugins ($PLGSREPO @ $PLGBRANCH)..."
        rm -rf "$WORK_DIR/plugins"
        git clone --depth=1 --recursive --branch="$PLGBRANCH" "$PLGREPO" "$WORK_DIR/plugins"
    fi
    echo "📂 Merging plugins into core..."
    rsync -a "$WORK_DIR/plugins/moodle/" "$MDLHOME/"
    rm -rf "$WORK_DIR"
fi

# 3. Composer dependencies (core + plugins)
echo "📦 Installing Composer dependencies..."
composer install --no-dev --classmap-authoritative --no-interaction

echo "🔐 Setting permissions..."
chown -R 33:33 "$MDLHOME"

# 4. Database upgrade
echo "💾 Running Database Upgrade..."
as_www php admin/cli/upgrade.php --non-interactive

echo "🧹 Clearing Caches..."
as_www php admin/cli/purge_caches.php

echo "🚀 Disabling Maintenance Mode..."
as_www php admin/cli/maintenance.php --disable

trap - EXIT
echo "✅ Moodle updated: $(grep '\$release' version.php | cut -d\' -f2)"
