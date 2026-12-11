#!/bin/sh
set -e # Exit immediately if a command fails

TARGET="${MDLHOME}"
DATAROOT="/var/www/moodledata"
ADMIN_PASS="${ADMIN_PASS:-M@0dl3ing}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@host.docker.internal}"

# Temporary working directories
WORK_DIR="/tmp/moodle_build"
MDLCORE="$WORK_DIR/core"
MDLPLGS="$WORK_DIR/plugins"

PLGREPO="https://github.com/${PLGSREPO}.git"

# ---------------------------------------------------------------
# db_check [connect|installed]
#   exit 0 = ok, 1 = connected but Moodle not installed, 2 = cannot connect
#   Uses native pgsql / mysqli (the same extensions Moodle uses).
# ---------------------------------------------------------------
db_check() {
    php -r '
        $t = getenv("DB_TYPE"); $h = getenv("DB_HOST"); $n = getenv("DB_NAME");
        $u = getenv("DB_USER"); $p = getenv("DB_PASS"); $mode = $argv[1];
        $sql = "SELECT 1 FROM mdl_config LIMIT 1";
        if ($t === "pgsql") {
            $q = function ($v) { return chr(39) . addcslashes($v, chr(39) . "\\") . chr(39); };
            $c = @pg_connect("host=" . $q($h) . " dbname=" . $q($n) . " user=" . $q($u)
                . " password=" . $q($p) . " connect_timeout=5");
            if (!$c) { exit(2); }
            if ($mode === "installed" && !@pg_query($c, $sql)) { exit(1); }
        } else {
            mysqli_report(MYSQLI_REPORT_OFF);
            $m = @new mysqli($h, $u, $p, $n);
            if ($m->connect_errno) { fwrite(STDERR, $m->connect_error . "\n"); exit(2); }
            if ($mode === "installed" && !$m->query($sql)) { exit(1); }
        }
        exit(0);
    ' -- "$1"
}

rm -rf $WORK_DIR && mkdir -p $WORK_DIR

# FIX: Add the target directory to the safe list for Git
echo "🛡️ Configuring Git safe directory..."
git config --global --add safe.directory "$TARGET"

if [ ! -d "$TARGET/.git" ]; then
    # 2. 🚀 Clone Core and Plugins
    echo "📥 Fetching Moodle Core ($MDLBRANCH)..."
    git clone --depth=1 --branch=$MDLBRANCH $MDLREPO $MDLCORE

    echo "📥 Fetching Custom Plugins ($PLGBRANCH)..."
    git clone --depth=1 --recursive --branch=$PLGBRANCH $PLGREPO $MDLPLGS

    # 3. 🧩 Merge Plugins into Core
    echo "📂 Merging plugins into core..."
    # We use -a (archive) to keep permissions and -v for visibility
    rsync -av $MDLPLGS/moodle/ $MDLCORE/

    # 4. 📦 Install Composer Dependencies
    # CRITICAL: This must happen after merging in case plugins have their own requirements
    echo "📦 Installing Composer dependencies..."
    cd $MDLCORE
    composer install --no-dev --classmap-authoritative

    mkdir -p "$MDLHOME"
    # Move everything including hidden files
    mv $MDLCORE/* $MDLHOME/
    mv $MDLCORE/.[!.]* $MDLHOME/ 2>/dev/null || true
else
    echo "ℹ️ Moodle code already exists, skipping clone."
    # Optional: Run composer install again in case dependencies changed
    cd "$TARGET"
    composer install --no-dev --classmap-authoritative
fi

# 5. 📝 config.php (only if missing - delete it to regenerate after changing .env)
if [ ! -f "$TARGET/config.php" ]; then
    echo "📝 Creating config.php ($DB_TYPE @ $DB_HOST)..."

    # dbcollation is a MySQL/MariaDB option only
    case "$DB_TYPE" in
        mariadb|mysqli|auroramysql) DBOPTIONS="['dbcollation' => 'utf8mb4_unicode_ci']" ;;
        *)                          DBOPTIONS="[]" ;;
    esac

    # HTTPS terminated at a reverse proxy -> Apache only sees HTTP.
    # Without sslproxy Moodle redirects to https forever (303 loop).
    case "$MOODLE_URL" in
        https://*) SSLPROXY="\$CFG->sslproxy  = true;" ;;
        *)         SSLPROXY="" ;;
    esac

    cat <<EOF > "$TARGET/config.php"
<?php
unset(\$CFG);
global \$CFG;
\$CFG = new stdClass();

\$CFG->dbtype    = '${DB_TYPE}';
\$CFG->dblibrary = 'native';
\$CFG->dbhost    = '${DB_HOST}';
\$CFG->dbname    = '${DB_NAME}';
\$CFG->dbuser    = '${DB_USER}';
\$CFG->dbpass    = '${DB_PASS}';
\$CFG->prefix    = 'mdl_';
\$CFG->dboptions = ${DBOPTIONS};

\$CFG->wwwroot   = '${MOODLE_URL}';
${SSLPROXY}
\$CFG->dataroot  = '${DATAROOT}';
\$CFG->admin     = 'admin';

\$CFG->routerconfigured = true;

\$CFG->directorypermissions = 0777;

require_once(__DIR__ . '/lib/setup.php');
EOF
fi

echo "🔐 Setting permissions..."
mkdir -p "$DATAROOT"
chown -R 33:33 "$TARGET" "$DATAROOT"

# 6. ⏳ Wait for the database to accept connections
echo "⏳ Waiting for database ($DB_TYPE @ $DB_HOST)..."
tries=0
until db_check connect; do
    tries=$((tries + 1))
    if [ "$tries" -ge 60 ]; then
        echo "❌ Database not reachable after 120s - check DB_HOST/DB_USER/DB_PASS and the db container logs."
        exit 1
    fi
    sleep 2
done
echo "✅ Database is up."

# 7. 🏗️ Install or upgrade (runs even if a previous attempt failed after the clone)
if db_check installed; then
    echo "🆙 Moodle already installed - running upgrade..."
    php $MDLHOME/admin/cli/upgrade.php --non-interactive
else
    echo "🏗️ Installing Moodle database..."
    mdlver=$(grep '$release' "$MDLHOME/version.php" | cut -d\' -f 2) # Gets Moodle Version
    php $MDLHOME/admin/cli/install_database.php --agree-license \
        --fullname="Moodle $mdlver" --shortname="Moodle $mdlver" \
        --adminpass="$ADMIN_PASS" --adminemail="$ADMIN_EMAIL"

    echo "ℹ️ Admin settings configuration..."
    echo "📂 System paths..."
    #php cfg.php --name=<configname> [--component=<componentname>] --set=<value>
    php $MDLHOME/admin/cli/cfg.php --name=pathtophp --set=/usr/local/bin/php
    php $MDLHOME/admin/cli/cfg.php --name=pathtodu --set=/usr/bin/du
    php $MDLHOME/admin/cli/cfg.php --name=pathtogs --set=/usr/bin/gs
    php $MDLHOME/admin/cli/cfg.php --name=pathtopdftoppm --set=/usr/bin/pdftoppm
    php $MDLHOME/admin/cli/cfg.php --name=pathtodot --set=/usr/bin/dot
    php $MDLHOME/admin/cli/cfg.php --name=aspellpath --set=/usr/bin/aspell
    php $MDLHOME/admin/cli/cfg.php --name=pathtopython --set=/usr/bin/python3
fi

# 8. 🗄️ External log database (only if LOGDB_HOST is set)
moodle-logdb

# Files created by the CLI (as root) must be writable by Apache (www-data = 33)
chown -R 33:33 "$DATAROOT"

# Run cron to finalize plugin installation and any pending tasks
#echo "🆙 Running cron -> null..."
#php $MDLHOME/admin/cli/cron.php >/dev/null

# Run checks to verify everything is set up correctly
# php $MDLHOME/admin/cli/checks.php

echo "✅ Moodle Init completed!!!"
