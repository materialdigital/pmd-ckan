#!/usr/bin/env bash
# PostgreSQL 13 -> 16 migration for a deployment (dump and restore, see docs/postgres-upgrade.md).
# Run from the deployment directory (where compose.yaml lives).
#
#   record checkout state BEFORE pulling (guide section 5): state-before-upgrade.env
#   phase1 appends the runtime DB fields (OLD_PG_VERSION, OLD_PG_MAJOR, OLD_TABLE_COUNTS)
#   ./scripts/pg-upgrade-13-to-16.sh phase1          # OLD stack still running (old Postgres needed)
#   ./scripts/pg-upgrade-13-to-16.sh phase2          # recreate volume, restore dump, fix permissions
#   docker compose pull && docker compose up -d --build   # start full stack (guide section 8.3)
#   ./scripts/pg-upgrade-13-to-16.sh verify
#
# Already on PG 16? Skip this script, use guide section 9 instead.
set -euo pipefail

BACKUP=pg_data_backup.tgz
DUMP=pg_dumpall.sql
STATE=state-before-upgrade.env     # checkout fields from guide section 5 (before pull), runtime DB fields appended by phase1
TARGET_PG_MAJOR="${TARGET_PG_MAJOR:-16}"
[ -f "$STATE" ] && . "./$STATE"    # sets OLD_PG_MAJOR, OLD_PG_VERSION, OLD_COMMIT, OLD_BRANCH

vol() {
  docker compose config --format json \
    | python3 -c 'import sys,json;print(json.load(sys.stdin)["volumes"]["pg_data"]["name"])'
}
db() { docker compose exec -T db sh -c "$1"; }

# number of tables in schema public of the CKAN and the DataStore database, "<ckan> <datastore>"
table_counts() {
  docker compose exec -T db sh -s <<'EOS'
for d in "$CKAN_DB" "$DATASTORE_DB"; do
  psql -U "$POSTGRES_USER" -d "$d" -Atc "select count(*) from pg_tables where schemaname = 'public'"
done | tr '\n' ' '
EOS
}

phase1() {
  VOL=$(vol); echo "pg_data volume: $VOL"
  RUN_VER=$(db 'psql -U "$POSTGRES_USER" -Atc "show server_version;"' | tr -d '\r')
  RUN_MAJOR=${RUN_VER%%.*}
  echo "running Postgres: $RUN_VER"
  TC=$(table_counts | tr -d '\r'); echo "tables in public (ckan datastore): $TC"
  if [ -n "${OLD_PG_MAJOR:-}" ] && [ "$OLD_PG_MAJOR" != "$RUN_MAJOR" ]; then
    echo "$STATE says old major $OLD_PG_MAJOR but the running server is $RUN_MAJOR, abort"; exit 1
  fi
  if [ ! -f "$STATE" ]; then
    # section 5 of the guide was skipped: write a minimal file (no submodule/Dockerfile info)
    cat > "$STATE" <<EOF
OLD_BRANCH="$(git branch --show-current)"
OLD_COMMIT="$(git rev-parse HEAD)"
EOF
    echo "wrote minimal $STATE (section 5 was skipped)"
  fi
  # append the runtime DB fields (the guide's section 5 only records checkout state)
  DATA_DIR_VER=$(docker compose exec -T db cat /var/lib/postgresql/data/PG_VERSION 2>/dev/null | tr -d '\r')
  grep -q '^OLD_PG_VERSION=' "$STATE" 2>/dev/null || echo "OLD_PG_VERSION=\"$RUN_VER\"" >> "$STATE"
  grep -q '^OLD_PG_MAJOR=' "$STATE" 2>/dev/null || echo "OLD_PG_MAJOR=\"$RUN_MAJOR\"" >> "$STATE"
  grep -q '^OLD_DATA_DIR_PG_VERSION=' "$STATE" 2>/dev/null || echo "OLD_DATA_DIR_PG_VERSION=\"$DATA_DIR_VER\"" >> "$STATE"
  grep -q '^OLD_TABLE_COUNTS=' "$STATE" 2>/dev/null || echo "OLD_TABLE_COUNTS=\"$TC\"" >> "$STATE"
  OLD_PG_MAJOR=$RUN_MAJOR
  # stop everything but db
  docker compose stop $(docker compose config --services | grep -vx db)

  docker run --rm -v "$VOL":/v -v "$PWD":/b alpine tar czf "/b/$BACKUP" -C /v .
  [ -s "$BACKUP" ] || { echo "backup empty, abort"; exit 1; }

  db 'pg_dumpall -U "$POSTGRES_USER"' > "$DUMP"
  grep -q 'dump complete' "$DUMP" || { echo "dump incomplete, abort"; exit 1; }
  ls -lh "$BACKUP" "$DUMP"
  echo "phase1 ok. Next: phase2"
}

phase2() {
  : "${OLD_PG_MAJOR:?no $STATE found, run phase1 first (or record the old version before the pull)}"
  [ -s "$BACKUP" ] && [ -s "$DUMP" ] || { echo "run phase1 first"; exit 1; }
  grep -q 'dump complete' "$DUMP" || { echo "dump incomplete, abort"; exit 1; }

  # code and submodule are already pulled (guide section 5); just check the new Postgres image
  head -1 ckan-docker/postgresql/Dockerfile        # expect FROM postgres:16-alpine
  NEW_MAJOR=$(sed -n 's/^FROM postgres:\([0-9][0-9]*\).*/\1/p' ckan-docker/postgresql/Dockerfile | head -1)
  echo "Postgres major: old $OLD_PG_MAJOR -> new ${NEW_MAJOR:-?} (target $TARGET_PG_MAJOR)"
  [ "$NEW_MAJOR" = "$TARGET_PG_MAJOR" ] || { echo "submodule not on PG$TARGET_PG_MAJOR, abort"; exit 1; }
  [ "$NEW_MAJOR" -gt "$OLD_PG_MAJOR" ] || { echo "new major is not newer than old ($OLD_PG_MAJOR), no dump/restore needed, abort"; exit 1; }

  VOL=$(vol); echo "pg_data volume: $VOL"
  docker compose down
  docker volume rm "$VOL"
  docker volume create "$VOL"                       # external volumes must exist

  docker compose up -d --build db
  DBID=$(docker compose ps -q db)
  until [ "$(docker inspect -f '{{.State.Health.Status}}' "$DBID")" = healthy ]; do sleep 2; done
  echo "db healthy"
  # "already exists" errors for roles/databases from the init scripts are expected
  docker compose exec -T db sh -c 'psql -U "$POSTGRES_USER" -d postgres' < "$DUMP" 2>&1 | tail -30

  # PG >= 15: a dump from PG <= 14 makes "postgres" the owner of schema public, so the database owner (the CKAN user)
  # can no longer create tables or indexes ("permission denied for schema public": CKAN migrations, DataStore tables).
  # Restore the PG15+ default (owner pg_database_owner, USAGE for everyone) in every non-template database.
  docker compose exec -T db sh -s <<'EOS'
for d in $(psql -U "$POSTGRES_USER" -d postgres -Atc "select datname from pg_database where not datistemplate and datname <> 'postgres'"); do
  psql -U "$POSTGRES_USER" -d "$d" -v ON_ERROR_STOP=1 -qc "ALTER SCHEMA public OWNER TO pg_database_owner; GRANT USAGE ON SCHEMA public TO PUBLIC;" && echo "schema public fixed in $d"
done
# pg_database_owner is whoever owns the DATABASE. A restored database can still belong to postgres, then the CKAN user
# cannot create anything in public. A fresh stack creates both databases with OWNER "$CKAN_DB_USER", so do the same.
for d in "$CKAN_DB" "$DATASTORE_DB"; do
  psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -qc "ALTER DATABASE \"$d\" OWNER TO \"$CKAN_DB_USER\";" && echo "database $d owned by $CKAN_DB_USER"
done
# Tables that belong to postgres (created or restored by the admin) break CKAN: the DataStore answers HTTP 409 on
# datastore_search, and the "datastore set-permissions" step in prerun fails ("permission denied for table ...") because
# the CKAN user may only change grants on tables it owns. Hand them to the CKAN user, as on a fresh stack.
for d in "$CKAN_DB" "$DATASTORE_DB"; do
  psql -U "$POSTGRES_USER" -d "$d" -v ON_ERROR_STOP=1 -qc "DO \$\$ DECLARE r record; BEGIN FOR r IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' AND tableowner = 'postgres' LOOP EXECUTE format('ALTER TABLE public.%I OWNER TO %I', r.tablename, '$CKAN_DB_USER'); END LOOP; END \$\$;" && echo "tables in $d owned by $CKAN_DB_USER"
done
EOS

  # md5 -> scram-sha-256 (PG16 image rejects md5 on network connections)
  docker compose exec -T db sh -c 'psql -U "$POSTGRES_USER" -v ON_ERROR_STOP=1 <<EOF
SET password_encryption = '"'"'scram-sha-256'"'"';
ALTER ROLE "$POSTGRES_USER" PASSWORD '"'"'$POSTGRES_PASSWORD'"'"';
ALTER ROLE "$CKAN_DB_USER" PASSWORD '"'"'$CKAN_DB_PASSWORD'"'"';
ALTER ROLE "$DATASTORE_READONLY_USER" PASSWORD '"'"'$DATASTORE_READONLY_PASSWORD'"'"';
EOF'
  db 'psql -U "$POSTGRES_USER" -c "select rolname, left(rolpassword,14) from pg_authid;"'   # expect SCRAM-SHA-256$

  echo "phase2 ok. Next: pull, build and start the full stack (guide section 8.3), then verify."
}

verify() {
  docker compose ps
  echo "Postgres before: ${OLD_PG_VERSION:-unknown} (commit ${OLD_COMMIT:-unknown})"
  echo "tables in public (ckan datastore) before: ${OLD_TABLE_COUNTS:-unknown}"
  echo "tables in public (ckan datastore) now:    $(table_counts | tr -d '\r')   (CKAN migrations and plugins may add tables, fewer than before means something was lost)"
  db 'psql -U "$POSTGRES_USER" -c "select version();"'              # PostgreSQL 16.x
  docker compose exec ckan ckan -c /srv/app/ckan.ini db version     # (head), else: ckan db upgrade

  # Ensure the sysadmin user exists (may be absent if it was never created before the dump,
  # or if the dump predates the first login setup).
  ADMIN_NAME="${CKAN_SYSADMIN_NAME:-ckan_admin}"
  ADMIN_PASS="${CKAN_SYSADMIN_PASSWORD:-}"
  ADMIN_EMAIL="${CKAN_SYSADMIN_EMAIL:-admin@example.com}"
  OUT=$(docker compose exec ckan ckan -c /srv/app/ckan.ini user show "$ADMIN_NAME" 2>/dev/null)
  if echo "$OUT" | grep -q "User:None\|User: None"; then
    echo "Sysadmin '$ADMIN_NAME' missing — creating..."
    docker compose exec ckan ckan -c /srv/app/ckan.ini user add "$ADMIN_NAME" \
      "password=$ADMIN_PASS" "email=$ADMIN_EMAIL"
    docker compose exec ckan ckan -c /srv/app/ckan.ini sysadmin add "$ADMIN_NAME"
    echo "Created sysadmin '$ADMIN_NAME'."
  else
    echo "Sysadmin '$ADMIN_NAME' exists — ok."
  fi

  docker compose logs db ckan --tail 40
  echo "Also: open a dataset with a DataStore resource and run datastore_search."
  echo "Keep $BACKUP, $DUMP and $STATE until verified, then delete them ($DUMP contains password hashes)."
}

case "${1:-}" in
  phase1) phase1 ;;
  phase2) phase2 ;;
  verify) verify ;;
  *) sed -n '2,12p' "$0"; exit 1 ;;
esac
