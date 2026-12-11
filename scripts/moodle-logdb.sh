#!/bin/sh
# Configure Moodle's "External database log" store (logstore_database) to write
# log events to a separate database instead of mdl_logstore_standard_log in the main DB.
#
# Uses from .env:
#   LOGDB_HOST   (required - if empty, nothing is done)
#   LOGDB_TYPE   mariadb | mysqli                     (default: mariadb)
#   LOGDB_NAME / LOGDB_USER / LOGDB_PASS
#   LOGDB_TABLE  table name in the log DB             (default: mdl_logstore_standard_log)
#   LOGDB_MODE   replace = only the external store     (default)
#                both    = keep writing to the standard store too
set -e

if [ -z "$LOGDB_HOST" ]; then
    echo "ℹ️ LOGDB_HOST not set - external log database not configured."
    exit 0
fi

MDLHOME="${MDLHOME:-/var/www/html}"
export LOGDB_TYPE="${LOGDB_TYPE:-mariadb}"
export LOGDB_NAME="${LOGDB_NAME:-moodle_logs}"
export LOGDB_USER="${LOGDB_USER:-$DB_USER}"
export LOGDB_PASS="${LOGDB_PASS:-$DB_PASS}"
export LOGDB_TABLE="${LOGDB_TABLE:-mdl_logstore_standard_log}"
LOGDB_MODE="${LOGDB_MODE:-replace}"

case "$DB_TYPE:$LOGDB_TYPE" in
    mariadb:mariadb|mariadb:mysqli|mysqli:mysqli|mysqli:mariadb) ;;
    *) echo "❌ moodle-logdb supports MariaDB/MySQL only (main: $DB_TYPE, logs: $LOGDB_TYPE)."; exit 1 ;;
esac

# 1. ⏳ Wait for the log database
echo "⏳ Waiting for log database ($LOGDB_HOST)..."
tries=0
until php -r 'mysqli_report(MYSQLI_REPORT_OFF);
        $m = @new mysqli(getenv("LOGDB_HOST"), getenv("LOGDB_USER"), getenv("LOGDB_PASS"), getenv("LOGDB_NAME"));
        exit($m->connect_errno ? 1 : 0);'; do
    tries=$((tries + 1))
    if [ "$tries" -ge 60 ]; then
        echo "❌ Log database not reachable after 120s - check LOGDB_HOST/LOGDB_USER/LOGDB_PASS."
        exit 1
    fi
    sleep 2
done

# 2. 🧱 Create the log table with the same structure as mdl_logstore_standard_log
echo "🧱 Ensuring table $LOGDB_NAME.$LOGDB_TABLE exists..."
php -r '
    mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);
    $main = new mysqli(getenv("DB_HOST"), getenv("DB_USER"), getenv("DB_PASS"), getenv("DB_NAME"));
    $logs = new mysqli(getenv("LOGDB_HOST"), getenv("LOGDB_USER"), getenv("LOGDB_PASS"), getenv("LOGDB_NAME"));
    $table = getenv("LOGDB_TABLE");
    $row = $main->query("SHOW CREATE TABLE mdl_logstore_standard_log")->fetch_row();
    $sql = preg_replace("/^CREATE TABLE `[^`]+`/", "CREATE TABLE IF NOT EXISTS `" . $table . "`", $row[1]);
    $sql = preg_replace("/ AUTO_INCREMENT=\\d+/", "", $sql);
    $logs->query($sql);
    echo "   OK\n";
'

# 3. ⚙️ Point logstore_database at the log DB
echo "⚙️ Configuring logstore_database..."
cfg() { php "$MDLHOME/admin/cli/cfg.php" --component=logstore_database --name="$1" --set="$2"; }
cfg dbdriver    "native/$LOGDB_TYPE"
cfg dbhost      "$LOGDB_HOST"
cfg dbname      "$LOGDB_NAME"
cfg dbuser      "$LOGDB_USER"
cfg dbpass      "$LOGDB_PASS"
cfg dbtable     "$LOGDB_TABLE"
cfg dbcollation "utf8mb4_unicode_ci"

# 4. ✅ Enable the store
if [ "$LOGDB_MODE" = "both" ]; then
    STORES="logstore_standard,logstore_database"
else
    STORES="logstore_database"
fi
php "$MDLHOME/admin/cli/cfg.php" --component=tool_log --name=enabled_stores --set="$STORES"
echo "✅ Log stores enabled: $STORES"
