#!/bin/bash
# Resets pgAdmin's own saved-state volume (pgadmin_data), forcing it to re-provision from
# scratch on next start -- servers.json and pgpass (PGPASS_FILE) get re-imported for real.
#
# Why this is needed at all: pgAdmin4's own docker entrypoint only copies PGPASS_FILE and
# imports servers.json when its internal config database (pgadmin4.db, inside pgadmin_data)
# doesn't exist yet -- see pgadmin4's pkg/docker/entrypoint.sh:
#   if [ ! -f /var/lib/pgadmin/pgadmin4.db ] && [ "${external_config_db_exists}" = "False" ]; then
# Once that file exists, that whole block -- including picking up a NEW or CHANGED pgpass
# entry -- is skipped forever, on every future restart, no matter how many times the
# container itself gets recreated. Adding a new server to servers.json/pgpass later (as
# happened when the "Infisical" server was added) never actually takes effect until
# pgadmin_data itself is wiped so pgadmin4.db gets created fresh.
#
# Safe by design: this only ever touches a volume whose name ends in "pgadmin_data" --
# pgAdmin is a GUI client, it has never stored a single row of actual database data. The
# "media"/postgres data (postgres_data) and Infisical's own secrets (its pgdata volume, in
# Scripts/infisical/docker-compose.yml) are completely separate volumes and are never
# touched by this script.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
COMPOSE_FILE="$REPO_ROOT/Scripts.Resolved/postgresql/docker-compose.yml"

if [ ! -f "$COMPOSE_FILE" ]; then
    echo "error: $COMPOSE_FILE not found -- run Expand-Templates.ps1 first." >&2
    exit 1
fi

echo "Stopping the postgresql stack (postgres, pgadmin4, sentinels)..."
docker compose -f "$COMPOSE_FILE" down

# Matched by suffix, not a loose substring -- "postgres_data" and any Infisical pgdata
# volume don't end in "pgadmin_data", so this can never accidentally pick up real data.
mapfile -t matches < <(docker volume ls --format '{{.Name}}' | grep -E 'pgadmin_data$' || true)

if [ ${#matches[@]} -eq 0 ]; then
    echo "error: no volume ending in 'pgadmin_data' found -- nothing to reset. Aborting without starting the stack back up; investigate before re-running." >&2
    exit 1
fi

if [ ${#matches[@]} -gt 1 ]; then
    echo "error: found more than one matching volume, refusing to guess which one:" >&2
    printf '  %s\n' "${matches[@]}" >&2
    echo "Remove the stale one manually, then re-run this script." >&2
    exit 1
fi

volume="${matches[0]}"
echo "Removing pgAdmin's saved-state volume: $volume"
docker volume rm "$volume"

echo "Starting the postgresql stack back up..."
docker compose -f "$COMPOSE_FILE" up -d

echo "Done. pgAdmin will re-provision from servers.json/pgpass fresh on this boot -- open it and confirm both servers auto-connect with no password prompt."
