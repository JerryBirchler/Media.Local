# Kafka Connect connector configs

Registration against Kafka Connect's REST API is now automatic: `docker compose up` for this stack
runs `register-connector.sh` in a one-shot `kafka-connect-register` container once `kafka-connect`
reports healthy (see `docker-compose.yml`). It's idempotent -- `GET`s the connector first, `POST`s
it if missing (new environment, or Kafka's broker data was wiped) or `PUT`s an update to its config
if it already exists (config drifted from the checked-in template). Nobody needs to hand-run the
curl commands below for a normal startup.

The manual steps remain useful for one-off debugging or an ad hoc config push outside a full
`docker compose up`. These are registered directly against Kafka Connect's REST API (`POST
/connectors`), which -- unlike `docker compose`, which interpolates `${VAR}` itself -- has no
built-in variable substitution at all. So `*.template.json` files here need to be resolved before
posting. Use `Expand-Templates.ps1` (repo root) for this, same as every other `${VAR}` template in
this repo -- there is no connector-specific substitution step:

```powershell
.\Expand-Templates.ps1 -SourceDir .\Scripts -OutputDir .\Scripts.Resolved `
    -Domain http://192.168.8.32:8088 -ProjectId <project-id> -Env dev

curl -X POST -H "Content-Type: application/json" `
  --data "@Scripts.Resolved\kafka\connectors\media-postgres-connector.template.json" `
  http://192.168.8.32:8083/connectors
```

To update an already-registered connector's config by hand (e.g. adding a table to
`table.include.list`), extract just the resolved file's `config` object and `PUT` it to
`/connectors/media-postgres-connector/config` instead of `POST`ing the whole file to `/connectors`
-- or just re-run `docker compose up` for this stack, which now does exactly that automatically.

## Adding a table to an already-running connector

`PUT`ting an updated `table.include.list` (and even restarting the connector afterward) does **not**
retroactively snapshot the newly-added table's existing rows -- confirmed empirically. The connector
is already past its one-time initial-snapshot phase and is in ongoing streaming mode; it only starts
capturing a newly-added table from whatever write happens *after* the config change. If you need the
table's pre-existing rows reflected too, either trigger a real write to each row you care about
(e.g. a no-op `UPDATE ... SET "UpdatedOn" = now()`), or use Debezium's incremental snapshot signaling
mechanism if a proper backfill is ever needed at scale.

Confirmed this table is genuinely in the underlying Postgres publication either way by querying
`pg_publication_tables` directly -- worth checking there before assuming a config problem if a new
table's topic doesn't appear right away; the delay is very likely this snapshot behavior, not a
misconfigured `table.include.list`.
