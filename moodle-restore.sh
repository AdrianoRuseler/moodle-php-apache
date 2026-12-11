#!/bin/sh
# Restore a backup made by moodle-backup.sh. Replaces the current database(s), moodledata and code.
# Run on the host, from the folder that has docker-compose.yml and .env.
#
#   ./moodle-restore.sh backups/20261211-143000          # asks for confirmation
#   ./moodle-restore.sh backups/20261211-143000 -y       # no prompt
#   SKIP_CODE=1 ./moodle-restore.sh <dir>                # keep current code, restore data only
#
# Works on a fresh server too: copy the backup folder + docker-compose.yml + .env, then run this.
set -e
cd "$(dirname "$0")"

SRC="${1:?Usage: $0 <backup-dir> [-y]}"
[ -f "$SRC/db.sql.gz" ] || { echo "❌ $SRC/db.sql.gz not found"; exit 1; }

set -a; . ./.env; set +a
MDLHOME="${MDLHOME:-/var/www/html}"
DATAROOT="/var/www/moodledata"

SERVICES=$(docker compose config --services)
has_service() { printf '%s\n' "$SERVICES" | grep -qx "$1"; }

if [ "$DB_TYPE" = "pgsql" ]; then DB_SERVICE="${DB_SERVICE:-moodle-db}"; else DB_SERVICE="${DB_SERVICE:-mariadb}"; fi
LOGDB_SERVICE="${LOGDB_SERVICE:-mariadb-logs}"

echo "📋 Backup: $SRC"
sed 's/^/   /' "$SRC/manifest.txt" 2>/dev/null || true

# Integrity check before touching anything
if [ -f "$SRC/SHA256SUMS" ]; then
    echo "🔍 Verifying checksums..."
    (cd "$SRC" && sha256sum -c --quiet SHA256SUMS)
fi

if [ "$2" != "-y" ]; then
    printf '⚠️  This REPLACES the current database, moodledata%s. Type "restore" to continue: ' \
        "$([ "$SKIP_CODE" = "1" ] || echo " and code")"
    read -r answer
    [ "$answer" = "restore" ] || { echo "Cancelled."; exit 1; }
fi

# 1. Stop web + cron, make sure the databases are up
echo "⏹️ Stopping moodle and moodle-cron..."
docker compose stop moodle moodle-cron 2>/dev/null || true

DBS="$DB_SERVICE"
[ -f "$SRC/logdb.sql.gz" ] && has_service "$LOGDB_SERVICE" && DBS="$DBS $LOGDB_SERVICE"
echo "▶️ Starting database services: $DBS"
docker compose up -d $DBS

wait_db() {
    echo "⏳ Waiting for $1..."
    i=0
    until docker compose exec -T "$1" sh -c "$2" >/dev/null 2>&1; do
        i=$((i + 1)); [ "$i" -ge 60 ] && { echo "❌ $1 not ready after 120s"; exit 1; }
        sleep 2
    done
}

vol() { e="$1"; shift; docker compose run --rm --no-deps -T --entrypoint "$e" moodle-cli "$@"; }

# 2. Main database
if [ "$DB_TYPE" = "pgsql" ]; then
    wait_db "$DB_SERVICE" 'pg_isready -h 127.0.0.1 -U "$POSTGRES_USER"'
    echo "💾 Restoring PostgreSQL database..."
    docker compose exec -T "$DB_SERVICE" sh -c \
        'psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d postgres \
           -c "DROP DATABASE IF EXISTS \"$POSTGRES_DB\" WITH (FORCE)" \
           -c "CREATE DATABASE \"$POSTGRES_DB\" OWNER \"$POSTGRES_USER\" ENCODING UTF8"'
    gunzip -c "$SRC/db.sql.gz" | docker compose exec -T "$DB_SERVICE" sh -c \
        'psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null'
else
    MYSQL_RESET='mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "
        DROP DATABASE IF EXISTS \`$MARIADB_DATABASE\`;
        CREATE DATABASE \`$MARIADB_DATABASE\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
        GRANT ALL PRIVILEGES ON \`$MARIADB_DATABASE\`.* TO \`$MARIADB_USER\`@\`%\`;"'
    MYSQL_IMPORT='mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" --default-character-set=utf8mb4 "$MARIADB_DATABASE"'

    wait_db "$DB_SERVICE" 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "SELECT 1"'
    echo "💾 Restoring MariaDB database..."
    docker compose exec -T "$DB_SERVICE" sh -c "$MYSQL_RESET"
    gunzip -c "$SRC/db.sql.gz" | docker compose exec -T "$DB_SERVICE" sh -c "$MYSQL_IMPORT"
fi

# 3. Log database
if [ -f "$SRC/logdb.sql.gz" ] && has_service "$LOGDB_SERVICE"; then
    wait_db "$LOGDB_SERVICE" 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "SELECT 1"'
    echo "💾 Restoring log database..."
    docker compose exec -T "$LOGDB_SERVICE" sh -c "$MYSQL_RESET"
    gunzip -c "$SRC/logdb.sql.gz" | docker compose exec -T "$LOGDB_SERVICE" sh -c "$MYSQL_IMPORT"
elif [ -f "$SRC/logdb.sql.gz" ]; then
    echo "⚠️ Backup has a log database but service '$LOGDB_SERVICE' does not exist - skipped."
fi

# 4. moodledata
echo "🗂️ Restoring moodledata..."
vol sh -c "find '$DATAROOT' -mindepth 1 -delete && tar -xzf - -C '$DATAROOT' && chown -R 33:33 '$DATAROOT'" \
    < "$SRC/moodledata.tar.gz"

# 5. Code
if [ "$SKIP_CODE" != "1" ] && [ -f "$SRC/code.tar.gz" ]; then
    echo "🗂️ Restoring code..."
    vol sh -c "find '$MDLHOME' -mindepth 1 -delete && tar -xzf - -C '$MDLHOME' && chown -R 33:33 '$MDLHOME'" \
        < "$SRC/code.tar.gz"
fi

# 6. Start web + cron (without re-running moodle-cli), clear caches
echo "▶️ Starting moodle and moodle-cron..."
docker compose up -d --no-deps moodle moodle-cron
sleep 3
docker compose exec -T -u www-data moodle php "$MDLHOME/admin/cli/maintenance.php" --disable >/dev/null || true
docker compose exec -T -u www-data moodle php "$MDLHOME/admin/cli/purge_caches.php" \
    && echo "🧹 Caches purged" || echo "⚠️ Could not purge caches - run purge_caches.php manually"

echo "✅ Restore complete from $SRC"
