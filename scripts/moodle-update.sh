#!/bin/sh
# Update Moodle code + database from inside the container.
# Run as www-data:  docker exec -u www-data moodle-app moodle-update
set -e

MDLHOME="${MDLHOME:-/var/www/html}"
cd "$MDLHOME"

# If anything fails, leave maintenance mode ON (safer) and say how to turn it off
trap 'echo "❌ Update failed - site is still in maintenance mode. After fixing, run: php $MDLHOME/admin/cli/maintenance.php --disable"' EXIT

echo "🚧 Enabling Maintenance Mode..."
php admin/cli/maintenance.php --enable

echo "📥 Pulling latest Moodle code..."
git pull

echo "💾 Running Database Upgrade..."
# --non-interactive ensures it doesn't wait for you to type 'yes'
php admin/cli/upgrade.php --non-interactive

echo "🧹 Clearing Caches..."
php admin/cli/purge_caches.php

echo "🚀 Disabling Maintenance Mode..."
php admin/cli/maintenance.php --disable

trap - EXIT
echo "✅ Moodle updated successfully!"
