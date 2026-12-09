#!/bin/sh
# Host-side wrapper: runs the update script baked into the image.
set -e

CONTAINER_NAME="${1:-moodle-app}"

docker exec -u www-data "$CONTAINER_NAME" moodle-update
