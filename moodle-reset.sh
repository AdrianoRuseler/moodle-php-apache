#!/bin/sh
# Demo-site reset: restore the "golden" backup and show a countdown bar
# ("This site will be reset in 10 mins 05 secs") until the next reset.
#
# 1. Set the site up the way it should look after every reset, then:
#      BACKUP_ROOT=./golden KEEP_DAYS=0 ./moodle-backup.sh
# 2. Schedule this script in root's crontab, matching RESET_MINUTES:
#      RESET_MINUTES=60  ->  0 * * * *     /path/moodle-reset.sh
#      RESET_MINUTES=30  ->  */30 * * * *  RESET_MINUTES=30 /path/moodle-reset.sh
#      RESET_MINUTES=120 ->  0 */2 * * *   RESET_MINUTES=120 /path/moodle-reset.sh
#    (use a value that divides 60, or a multiple of 60 that divides 1440)
#
#   ./moodle-reset.sh --banner-only   # only (re)write the countdown, no reset
set -e
cd "$(dirname "$0")"

RESET_MINUTES="${RESET_MINUTES:-60}"
GOLDEN="${GOLDEN:-$(ls -d golden/*/ 2>/dev/null | sort | tail -n 1)}"

set -a; . ./.env; set +a
MDLHOME="${MDLHOME:-/var/www/html}"

# Never run two resets at the same time
exec 9>/tmp/moodle-reset.lock
flock -n 9 || { echo "⏭️ Another reset is still running - skipping."; exit 0; }

if [ "$1" != "--banner-only" ]; then
    [ -n "$GOLDEN" ] && [ -f "$GOLDEN/db.sql.gz" ] || {
        echo "❌ No golden backup found. Create one: BACKUP_ROOT=./golden KEEP_DAYS=0 ./moodle-backup.sh"
        exit 1
    }
    echo "🔄 $(date '+%F %T') Resetting site from $GOLDEN"
    # Code stays as is - only databases + moodledata go back to the golden state
    SKIP_CODE=1 ./moodle-restore.sh "$GOLDEN" -y
fi

# Next reset time, aligned to the cron schedule in the host's local time zone
NOW=$(date +%s)
LOCAL_AS_UTC=$(TZ=UTC date -d "$(date '+%F %T')" +%s)
OFFSET=$((LOCAL_AS_UTC - NOW))
STEP=$((RESET_MINUTES * 60))
NEXT=$(( (LOCAL_AS_UTC / STEP + 1) * STEP - OFFSET ))
echo "⏱️ Next reset: $(date -d "@$NEXT" '+%F %T %Z')"

# Countdown bar - injected on every page via Site administration > Appearance > Additional HTML
BANNER=$(cat <<EOF
<style>body{padding-bottom:2.6em}#mdl-reset-timer{position:fixed;left:0;right:0;bottom:0;z-index:1100;background:#f0ad4e;color:#1d2125;text-align:center;font:600 14px/2.6em system-ui,sans-serif;box-shadow:0 -1px 4px rgba(0,0,0,.2)}</style>
<div id="mdl-reset-timer" role="status">&nbsp;</div>
<script>
(function () {
    var resetAt = ${NEXT}000, el = document.getElementById('mdl-reset-timer');
    function two(n) { return n < 10 ? '0' + n : n; }
    function tick() {
        var s = Math.floor((resetAt - Date.now()) / 1000);
        if (s <= 0) {
            el.textContent = 'This site is being reset now. The page will reload shortly...';
            setTimeout(function () { location.reload(); }, 60000);
            return;
        }
        var h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60), sec = s % 60;
        el.textContent = 'This site will be reset in ' + (h ? h + ' hours ' : '') + m + ' mins ' + two(sec) + ' secs';
        setTimeout(tick, 1000);
    }
    tick();
})();
</script>
EOF
)

docker compose exec -T -u www-data moodle \
    php "$MDLHOME/admin/cli/cfg.php" --name=additionalhtmltopofbody --set="$BANNER"
echo "✅ Countdown banner updated"
