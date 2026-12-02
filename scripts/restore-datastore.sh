#!/usr/bin/env bash
# Rebuild missing DataStore tables with the csvtocsvw extension.
# Finds resources that CKAN flags as datastore_active but whose DataStore table is missing and queues
# csvtocsvw_annotate for each (it recreates the metadata resource, drops the old DataStore and loads the rows again).
# Logs in as the sysadmin (CKAN_SYSADMIN_NAME from .env) with a temporary API token that is revoked at the end.
#
# Run in the deployment folder (where compose.yaml lives):
#   DRY=1 ./scripts/restore-datastore.sh     # only list what is missing
#   ./scripts/restore-datastore.sh           # queue the jobs; follow them with: docker compose logs -f ckan | grep -i csvtocsvw
set -euo pipefail
DRY="${DRY:-0}"

ids=$(docker compose exec -T db sh -s <<'EOS'
psql -U "$POSTGRES_USER" -d "$CKAN_DB" -Atc "select id from resource where state = 'active' and extras::text like '%\"datastore_active\": true%'"
EOS
)
ids=$(printf '%s' "$ids" | tr -d '\r')
[ -n "$ids" ] || { echo "no resource is flagged datastore_active, nothing to do"; exit 0; }
echo "flagged datastore_active: $(printf '%s\n' $ids | wc -l) resources"

# shellcheck disable=SC2086
docker compose exec -T -e DRY="$DRY" ckan sh -s -- $ids <<'EOS'
API=http://localhost:5000/api/3/action
USER_NAME="${CKAN_SYSADMIN_NAME:-ckan_admin}"
TOKEN=$(ckan -c /srv/app/ckan.ini user token add "$USER_NAME" restore-datastore | tail -1 | tr -d '[:space:]')
[ -n "$TOKEN" ] || { echo "could not create an API token for $USER_NAME"; exit 1; }
missing=0; queued=0
for id in "$@"; do
  code=$(wget -q -S -O /dev/null --header="Authorization: $TOKEN" "$API/datastore_search?resource_id=$id&limit=0" 2>&1 | awk '/HTTP\//{print $2; exit}')
  if [ "$code" = 200 ]; then echo "ok       $id (DataStore table exists)"; continue; fi
  # only 404 means "no table"; 409 and others are database errors on an existing table (typically owned by postgres,
  # fix: ALTER TABLE ... OWNER TO the CKAN user, see docs/postgres-upgrade.md). Reloading from the CSV would be wrong.
  if [ "$code" != 404 ]; then echo "ERROR    $id (datastore_search: HTTP ${code:-none}), table may exist: check owner and permissions, skipped"; continue; fi
  missing=$((missing+1))
  if [ "$DRY" = 1 ]; then echo "missing  $id (datastore_search: HTTP ${code:-none}), dry run"; continue; fi
  out=$(wget -qO- --header="Authorization: $TOKEN" --header="Content-Type: application/json" \
        --post-data="{\"resource_id\":\"$id\"}" "$API/csvtocsvw_annotate" 2>&1 || true)
  if printf '%s' "$out" | grep -q '"success": *true'; then queued=$((queued+1)); echo "queued   $id"
  else echo "FAILED   $id: $(printf '%s' "$out" | head -c 200)"; fi
done
echo "missing: $missing, queued: $queued"
# revoke the temporary token (same lookup as config/ckan/02_backgroundjobs.sh)
for tid in $(ckan -c /srv/app/ckan.ini user token list "$USER_NAME" 2>/dev/null \
             | sed -n 's/^[[:space:]]*\[\([^]]*\)\][[:space:]]*restore-datastore[[:space:]].*/\1/p'); do
  ckan -c /srv/app/ckan.ini user token revoke "$tid" >/dev/null 2>&1 || true
done
EOS
