#!/bin/sh
# Host-side wrapper - run from the folder that has docker-compose.yml and .env
set -e
cd "$(dirname "$0")"

# Update core + plugins + database (runs in a throw-away moodle-cli container)
docker compose run --rm --entrypoint moodle-update moodle-cli

# Restart the web server so PHP OPcache picks up the new code
docker compose restart moodle
