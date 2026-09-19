#!/bin/sh
# Idempotently registers (or updates) the Debezium Postgres connector against Kafka Connect's
# REST API. Runs as a one-shot container on every `docker compose up` for this stack, gated on
# kafka-connect's own healthcheck -- see the "kafka-connect-register" service in docker-compose.yml.
#
# Kafka Connect persists registered connector configs in Kafka's own topics (CONFIG_STORAGE_TOPIC
# etc, set on the kafka-connect service), not in the kafka-connect container itself, so on any
# environment where that data already exists this is a no-op PUT that just confirms the live
# config still matches the checked-in template. It only does real work the first time: a brand
# new environment, or one where Kafka's broker data was wiped.
set -eu

CONNECT_URL="http://127.0.0.1:8083"
CONNECTOR_NAME="media-postgres-connector"
CONFIG_FILE="/connectors/media-postgres-connector.json"

if [ ! -f "$CONFIG_FILE" ]; then
    echo "Connector config file not found at $CONFIG_FILE -- check the docker-compose volume mount." >&2
    exit 1
fi

# kafka-connect's healthcheck only confirms the REST listener's TCP port is open, not that the
# worker has finished internal startup/rebalancing -- so retry briefly instead of failing on the
# first transient connection refusal/500 right after the container reports healthy.
attempt=1
max_attempts=10
until status=$(curl -s -o /dev/null -w "%{http_code}" "$CONNECT_URL/connectors/$CONNECTOR_NAME" 2>/dev/null); do
    if [ "$attempt" -ge "$max_attempts" ]; then
        echo "Kafka Connect REST API at $CONNECT_URL never became reachable after $max_attempts attempts." >&2
        exit 1
    fi
    echo "Kafka Connect REST API not reachable yet, retrying ($attempt/$max_attempts)..."
    attempt=$((attempt + 1))
    sleep 3
done

if [ "$status" = "200" ]; then
    echo "Connector '$CONNECTOR_NAME' already registered -- updating its config to match the checked-in template (safe to re-run, no-op if unchanged)."
    jq '.config' "$CONFIG_FILE" > /tmp/connector-config.json
    curl -sf -X PUT -H "Content-Type: application/json" \
        --data "@/tmp/connector-config.json" \
        "$CONNECT_URL/connectors/$CONNECTOR_NAME/config" > /dev/null
    echo "Connector config confirmed/updated."
elif [ "$status" = "404" ]; then
    echo "Connector '$CONNECTOR_NAME' not registered yet -- registering it now."
    curl -sf -X POST -H "Content-Type: application/json" \
        --data "@$CONFIG_FILE" \
        "$CONNECT_URL/connectors" > /dev/null
    echo "Connector registered."
else
    echo "Unexpected HTTP $status checking for connector '$CONNECTOR_NAME' -- not safe to guess whether it's registered, failing." >&2
    exit 1
fi
