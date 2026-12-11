#!/bin/sh
# Back up a Moodle Docker stack: database, log database, moodledata, code (incl. config.php).
# Run on the host, from the folder that has docker-compose.yml and .env.
#
#   ./moodle-backup.sh                 # backup to ./backups/<date>, site in maintenance mode meanwhile
#   ./moodle-backup.sh --no-maintenance   # keep the site online (DB dump is still consistent)
#
# Options via environment:
#   BACKUP_ROOT=./backups   KEEP_DAYS=7   DB_SERVICE / LOGDB_SERVICE (auto-detected)
#   COMPOSE_FILE=docker-compose-pgsql.yml for the PostgreSQL stack
set -e
cd "$(dirname "$0")"

MAINTENANCE=1
[ "$1" = "--no-maintenance" ] && MAINTENANCE=0

# Load .env (DB_TYPE, DB_NAME, MDLHOME, LOGDB_HOST, ...)
set -a; . ./.env; set +a
MDLHOME="${MDLHOME:-/var/www/html}"
DATAROOT="/var/www/moodledata"
BACKUP_ROOT="${BACKUP_ROOT:-./backups}"
KEEP_DAYS="${KEEP_DAYS:-7}"

SERVICES=$(docker compose config --services)
has_service() { printf '%s\n' "$SERVICES" | grep -qx "$1"; }
is_running()  { docker compose ps --status running --services | grep -qx "$1"; }

if [ "$DB_TYPE" = "pgsql" ]; then DB_SERVICE="${DB_SERVICE:-moodle-db}"; else DB_SERVICE="${DB_SERVICE:-mariadb}"; fi
LOGDB_SERVICE="${LOGDB_SERVICE:-mariadb-logs}"
has_service "$DB_SERVICE" || { echo "❌ DB service '$DB_SERVICE' not found - set DB_SERVICE=<name>"; exit 1; }

DEST="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DEST" && chmod 700 "$BACKUP_ROOT" "$DEST"
echo "📦 Backing up to $DEST"

# Throw-away container with all volumes mounted (no DB/web dependencies started)
vol() { e="$1"; shift; docker compose run --rm --no-deps -T --entrypoint "$e" moodle-cli "$@"; }

maintenance() {
    is_running moodle && docker compose exec -T -u www-data moodle \
        php "$MDLHOME/admin/cli/maintenance.php" "--$1" >/dev/null && echo "🚧 Maintenance mode: $1d"
    return 0
}

if [ "$MAINTENANCE" = "1" ]; then
    trap 'maintenance disable' EXIT
    maintenance enable
fi

# 1. Main database
echo "💾 Dumping database ($DB_TYPE, $DB_SERVICE)..."
if [ "$DB_TYPE" = "pgsql" ]; then
    docker compose exec -T "$DB_SERVICE" sh -c \
        'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --no-privileges' | gzip > "$DEST/db.sql.gz"
else
    docker compose exec -T "$DB_SERVICE" sh -c \
        'mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --single-transaction --quick --routines \
         --default-character-set=utf8mb4 "$MARIADB_DATABASE"' | gzip > "$DEST/db.sql.gz"
fi

# 2. Log database (only if configured)
if [ -n "$LOGDB_HOST" ] && has_service "$LOGDB_SERVICE"; then
    echo "💾 Dumping log database ($LOGDB_SERVICE)..."
    docker compose exec -T "$LOGDB_SERVICE" sh -c \
        'mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --single-transaction --quick \
         --default-character-set=utf8mb4 "$MARIADB_DATABASE"' | gzip > "$DEST/logdb.sql.gz"
fi

# 3. moodledata (caches/sessions/temp are rebuilt by Moodle, so skipped)
echo "🗂️ Archiving moodledata..."
vol tar -czf - -C "$DATAROOT" \
    --exclude=./cache --exclude=./localcache --exclude=./sessions \
    --exclude=./temp --exclude=./trashdir . > "$DEST/moodledata.tar.gz"

# 4. Code: core + plugins + config.php + .plugins-release
echo "🗂️ Archiving code ($MDLHOME)..."
vol tar -czf - -C "$MDLHOME" . > "$DEST/code.tar.gz"

[ "$MAINTENANCE" = "1" ] && { maintenance disable; trap - EXIT; }

# 5. Manifest, .env copy (has passwords - folder is chmod 700), checksums
RELEASE=$(vol grep '\$release' "$MDLHOME/version.php" | cut -d\' -f2 || true)
{
    echo "date=$(date -Iseconds)"
    echo "moodle_release=$RELEASE"
    echo "db_type=$DB_TYPE"
    echo "db_service=$DB_SERVICE"
    echo "logdb=$([ -f "$DEST/logdb.sql.gz" ] && echo yes || echo no)"
    echo "php_version=$PHP_VERSION"
} > "$DEST/manifest.txt"
cp .env "$DEST/env.backup" && chmod 600 "$DEST/env.backup"

echo "🔍 Verifying archives..."
for f in "$DEST"/*.gz; do gzip -t "$f"; done
(cd "$DEST" && sha256sum ./*.gz > SHA256SUMS)

# 6. Retention
if [ "$KEEP_DAYS" -gt 0 ] 2>/dev/null; then
    find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -mtime +"$KEEP_DAYS" -exec rm -rf {} + -print \
        | sed 's/^/🧹 Removed old backup: /'
fi

echo "✅ Backup complete: $DEST ($(du -sh "$DEST" | cut -f1)) - Moodle $RELEASE"
