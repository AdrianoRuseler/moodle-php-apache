#!/bin/sh
# Install Moodle core (git) + plugins from the latest GitHub *release* (.tar.xz asset).
# First run: clone core, apply plugins, create config.php, install the database.
# Later runs: re-apply the latest plugin release and upgrade the database.
set -e # Exit immediately if a command fails

TARGET="${MDLHOME:-/var/www/html}"
MDLHOME="$TARGET"
DATAROOT="/var/www/moodledata"
ADMIN_PASS="${ADMIN_PASS:-M@0dl3ing}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@host.docker.internal}"

# Temporary working directories
WORK_DIR="/tmp/moodle_build"
MDLCORE="$WORK_DIR/core"
MDLPLGS="$WORK_DIR/plugins"

# ---------------------------------------------------------------
# db_check [connect|installed]
#   exit 0 = ok, 1 = connected but Moodle not installed, 2 = cannot connect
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

wait_db() {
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
}

MAINT_ON=0
maintenance_on() {
    if [ "$MAINT_ON" = "0" ] && [ -f "$TARGET/config.php" ] && db_check installed; then
        php $MDLHOME/admin/cli/maintenance.php --enable
        MAINT_ON=1
    fi
}

echo "🚀 Starting Deployment to $TARGET"
# 1. Prepare Workspace
rm -rf $WORK_DIR && mkdir -p $MDLPLGS

# FIX: Add the target directory to the safe list for Git
echo "🛡️ Configuring Git safe directory..."
git config --global --add safe.directory "$TARGET"

# 2. 🔎 Core: is there a newer commit on MDLBRANCH? (existing installs only)
#    CORE_AUTOUPDATE=0 in .env turns this off.
CORE_CHANGED=0
if [ -d "$TARGET/.git" ] && [ "${CORE_AUTOUPDATE:-1}" = "1" ]; then
    cd "$TARGET"
    CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD)
    TARGET_BRANCH="${MDLBRANCH:-$CURRENT_BRANCH}"
    [ "$CURRENT_BRANCH" != "$TARGET_BRANCH" ] && git remote set-branches origin "$TARGET_BRANCH"
    echo "📥 Checking Moodle core ($TARGET_BRANCH)..."
    git fetch --depth=1 origin "$TARGET_BRANCH"
    CORE_BEFORE=$(git rev-parse HEAD)
    CORE_AFTER=$(git rev-parse FETCH_HEAD)
    if [ "$CORE_BEFORE" != "$CORE_AFTER" ] || [ "$CURRENT_BRANCH" != "$TARGET_BRANCH" ]; then
        CORE_CHANGED=1
        echo "🆕 Core update: $CURRENT_BRANCH@$(git rev-parse --short HEAD) -> $TARGET_BRANCH@$(git rev-parse --short FETCH_HEAD)"
    else
        echo "✅ Core is up to date ($TARGET_BRANCH@$(git rev-parse --short HEAD))."
    fi
fi

# 3. Look up the latest plugins release (.tar.xz asset)
# The applied release tag is stored here, so a restart does not re-apply the same release
RELEASE_FILE="$TARGET/.plugins-release"
APPLIED_TAG=$(cat "$RELEASE_FILE" 2>/dev/null || true)

echo "📥 Checking latest release of $PLGSREPO on GitHub..."
RELEASE_JSON=$(curl -fsSL "https://api.github.com/repos/$PLGSREPO/releases/latest")
RELEASE_TAG=$(printf '%s' "$RELEASE_JSON" | grep -o '"tag_name": *"[^"]*"' | head -n 1 | cut -d '"' -f 4)
DOWNLOAD_URL=$(printf '%s' "$RELEASE_JSON" \
    | grep -o '"browser_download_url": *"[^"]*\.tar\.xz"' \
    | head -n 1 | cut -d '"' -f 4)

if [ -z "$DOWNLOAD_URL" ]; then
    echo "❌ Error: Could not find a .tar.xz asset in the latest release of $PLGSREPO."
    exit 1
fi

# Plugins are (re)applied when the release is new OR the core changed
# (a core update resets core files that plugins may overwrite).
APPLY_PLUGINS=1
if [ -d "$TARGET/.git" ] && [ "$CORE_CHANGED" = "0" ] && [ -n "$RELEASE_TAG" ] && [ "$RELEASE_TAG" = "$APPLIED_TAG" ]; then
    echo "✅ Plugins release $RELEASE_TAG already applied - skipping download."
    APPLY_PLUGINS=0
else
    echo "🔗 Release ${RELEASE_TAG:-?} (applied: ${APPLIED_TAG:-none}): $DOWNLOAD_URL"
    wget -q "$DOWNLOAD_URL" -O "$WORK_DIR/plugins-update.tar.xz"

    echo "📦 Extracting plugins..."
    tar -xJf "$WORK_DIR/plugins-update.tar.xz" -C "$MDLPLGS"
    if [ ! -d "$MDLPLGS/moodle" ]; then
        echo "❌ Error: release archive has no top-level 'moodle/' folder."
        exit 1
    fi
fi

if [ ! -d "$TARGET/.git" ]; then
    # 4. 🚀 Fresh install: clone Core
    echo "📥 Fetching Moodle Core ($MDLBRANCH)..."
    git clone --depth=1 --branch=$MDLBRANCH $MDLREPO $MDLCORE

    # 5. 🧩 Merge Plugins into Core
    echo "📂 Merging plugins into core..."
    rsync -a $MDLPLGS/moodle/ $MDLCORE/

    # 6. 📦 Install Composer Dependencies (after merging: plugins may add requirements)
    echo "📦 Installing Composer dependencies..."
    cd $MDLCORE
    composer install --no-dev --classmap-authoritative --no-interaction

    mkdir -p "$TARGET"
    # Move everything including hidden files
    mv $MDLCORE/* $TARGET/
    mv $MDLCORE/.[!.]* $TARGET/ 2>/dev/null || true
elif [ "$CORE_CHANGED" = "1" ] || [ "$APPLY_PLUGINS" = "1" ]; then
    # Existing site: code is about to change -> maintenance mode first
    [ -f "$TARGET/config.php" ] && wait_db
    maintenance_on
    cd "$TARGET"
    if [ "$CORE_CHANGED" = "1" ]; then
        echo "🔀 Updating core to $TARGET_BRANCH..."
        # forget the applied tag first: if this run fails, the next one re-applies plugins
        rm -f "$RELEASE_FILE"
        # untracked files (plugins, config.php, vendor/) are kept
        git checkout -B "$TARGET_BRANCH" FETCH_HEAD --force
    fi
    echo "📂 Applying plugins release $RELEASE_TAG..."
    rsync -a $MDLPLGS/moodle/ $TARGET/
    composer install --no-dev --classmap-authoritative --no-interaction
fi
rm -rf "$WORK_DIR"
[ -n "$RELEASE_TAG" ] && [ "$APPLY_PLUGINS" = "1" ] && echo "$RELEASE_TAG" > "$RELEASE_FILE"

# 7. 📝 config.php (only if missing - delete it to regenerate after changing .env)
if [ ! -f "$TARGET/config.php" ]; then
    echo "📝 Creating config.php ($DB_TYPE @ $DB_HOST)..."

    # dbcollation is a MySQL/MariaDB option only
    case "$DB_TYPE" in
        mariadb|mysqli|auroramysql) DBOPTIONS="['dbcollation' => 'utf8mb4_unicode_ci']" ;;
        *)                          DBOPTIONS="[]" ;;
    esac

    # HTTPS terminated at a reverse proxy -> Apache only sees HTTP.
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

# 8. ⏳ Wait for the database to accept connections
wait_db

# 9. 🏗️ Install or upgrade
if db_check installed; then
    # upgrade.php --is-pending exits 2 when an upgrade is needed, 0 when not
    pending=0
    php $MDLHOME/admin/cli/upgrade.php --is-pending >/dev/null 2>&1 || pending=$?
    if [ "$pending" = "2" ]; then
        echo "🆙 Running Upgrade..."
        maintenance_on
        php $MDLHOME/admin/cli/upgrade.php --non-interactive
    else
        echo "✅ No upgrade needed."
    fi
    if [ "$MAINT_ON" = "1" ]; then
        # code changed (core and/or plugins) -> drop cached JS/templates/strings
        php $MDLHOME/admin/cli/purge_caches.php
        php $MDLHOME/admin/cli/maintenance.php --disable
        MAINT_ON=0
    fi
else
    echo "🏗️ Installing Moodle database..."
    mdlver=$(grep '$release' "$MDLHOME/version.php" | cut -d\' -f 2) # Gets Moodle Version
    php $MDLHOME/admin/cli/install_database.php --agree-license \
        --fullname="Moodle $mdlver" --shortname="Moodle $mdlver" \
        --adminpass="$ADMIN_PASS" --adminemail="$ADMIN_EMAIL"

    echo "ℹ️ Admin settings configuration..."
    echo "📂 System paths..."
    php $MDLHOME/admin/cli/cfg.php --name=pathtophp --set=/usr/local/bin/php
    php $MDLHOME/admin/cli/cfg.php --name=pathtodu --set=/usr/bin/du
    php $MDLHOME/admin/cli/cfg.php --name=pathtogs --set=/usr/bin/gs
    php $MDLHOME/admin/cli/cfg.php --name=pathtopdftoppm --set=/usr/bin/pdftoppm
    php $MDLHOME/admin/cli/cfg.php --name=pathtodot --set=/usr/bin/dot
    php $MDLHOME/admin/cli/cfg.php --name=aspellpath --set=/usr/bin/aspell
    php $MDLHOME/admin/cli/cfg.php --name=pathtopython --set=/usr/bin/python3
fi

# 10. 🗄️ External log database (only if LOGDB_HOST is set)
moodle-logdb

# Files created by the CLI (as root) must be writable by Apache (www-data = 33)
chown -R 33:33 "$DATAROOT"

echo "✅ Moodle Init completed!!!"
