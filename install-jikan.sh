#!/usr/bin/env bash
#
# install-jikan.sh
#
# Self-hosted Jikan (MyAnimeList API) stack installer, wired for use as the
# JIKAN_API_BASE backend for aiometadata (https://github.com/cedya77/aiometadata).
#
# Storage: FerretDB 2.7 (MongoDB wire protocol) on PostgreSQL 15 + DocumentDB,
# replacing the previous single mongod container.
#
# Run this from an empty directory you create yourself, e.g.:
#   mkdir jikan && cd jikan && curl -O .../install-jikan.sh && bash install-jikan.sh
#
set -euo pipefail

# ---------------------------------------------------------------------------
# 0. Sanity checks
# ---------------------------------------------------------------------------
command -v docker >/dev/null 2>&1 || { echo "docker is not installed or not on PATH."; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "docker compose (v2 plugin) is required."; exit 1; }

if [ -f compose.yaml ] || [ -f docker-compose.yaml ]; then
  echo "A compose file already exists in this directory."
  read -rp "Continue and overwrite generated files (secrets are preserved)? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || exit 1
fi

# ---------------------------------------------------------------------------
# 1. Ask which Docker network aiometadata is reachable on
# ---------------------------------------------------------------------------
echo
echo "Jikan needs to share a Docker network with your aiometadata container so"
echo "it can be reached at http://jikan_rest:8080/v4"
echo
read -rp "What Docker network would you like to add Jikan to? " NET_NAME

if [ -z "$NET_NAME" ]; then
  echo "A network name is required."
  exit 1
fi

if docker network inspect "$NET_NAME" >/dev/null 2>&1; then
  echo "Found existing network '$NET_NAME' — will attach Jikan to it."
else
  echo "Network '$NET_NAME' does not exist yet."
  read -rp "Create it now? [Y/n] " create_ans
  if [[ ! "$create_ans" =~ ^[Nn]$ ]]; then
    docker network create "$NET_NAME"
    echo "Created network '$NET_NAME'."
    echo "NOTE: make sure your aiometadata compose stack also joins this network"
    echo "      (add it under a top-level 'networks:' + service 'networks:' entry),"
    echo "      or Jikan won't be reachable from it."
  else
    echo "Aborting — network must exist first."
    exit 1
  fi
fi

# ---------------------------------------------------------------------------
# 2. Generate secrets (idempotent — won't clobber existing ones on rerun)
#
#    FerretDB stores no users of its own: the app authenticates against
#    PostgreSQL, so there is exactly one credential pair now. The old
#    admin/app split (jikanadmin + jikan) is gone.
# ---------------------------------------------------------------------------
mkdir -p secrets
gen_secret() {
  local file="$1" value="$2"
  if [ ! -f "secrets/$file" ]; then
    printf '%s' "$value" > "secrets/$file"
    echo "generated secrets/$file"
  fi
}

gen_secret "db_username.txt" "jikan"
gen_secret "db_app_username.txt" "jikanapp"
[ -f secrets/db_password.txt ]       || openssl rand -hex 24 | tr -d '\n' > secrets/db_password.txt
[ -f secrets/db_app_password.txt ]   || openssl rand -hex 24 | tr -d '\n' > secrets/db_app_password.txt
[ -f secrets/redis_password.txt ]    || openssl rand -hex 24 | tr -d '\n' > secrets/redis_password.txt
[ -f secrets/typesense_api_key.txt ] || openssl rand -hex 24 | tr -d '\n' > secrets/typesense_api_key.txt

# Pre-existing files from the mongod-based installer are now unused.
for stale in secrets/db_admin_username.txt secrets/db_admin_password.txt; do
  [ -f "$stale" ] && { rm -f "$stale"; echo "removed unused $stale"; }
done

## FERRETDB: the connection URL must carry the password in plaintext (no
## *_FILE support, and the image is distroless), so it lives in an env file
## rather than in compose.yaml. Regenerated every run; the password file
## itself is preserved, so this stays consistent with an initialised cluster.
printf 'FERRETDB_POSTGRESQL_URL=postgres://jikan:%s@jikan_postgres:5432/postgres\n' \
  "$(cat secrets/db_password.txt)" > secrets/ferretdb.env

chmod 700 secrets
chmod 644 secrets/*.txt        # bind-mounted; jikan_rest reads as uid 10001
chmod 600 secrets/ferretdb.env # read by compose on the host only

# ---------------------------------------------------------------------------
# 3. Write RepositoryQuery.php (RoadRunner memoised-builder patch)
# ---------------------------------------------------------------------------
cat > RepositoryQuery.php << 'EOF'
<?php

namespace App\Support;

use App\Contracts\RepositoryQuery as RepositoryQueryContract;
use Illuminate\Contracts\Database\Query\Builder;
use Illuminate\Support\Collection;
use Laravel\Scout\Builder as ScoutBuilder;

class RepositoryQuery extends RepositoryQueryBase implements RepositoryQueryContract
{
    public function filter(Collection $params): Builder|ScoutBuilder
    {
        // queryable() memoises the builder. Repositories are singletons that outlive
        // a request under RoadRunner, so the memoised instance accumulates every
        // previous request's where clauses (genre A AND genre B AND ... => 0 results).
        // Always start from a fresh builder.
        return $this->queryable(true)->filter($params);
    }

    public function search(string $keywords, ?\Closure $callback = null): ScoutBuilder
    {
        return $this->searchable($keywords, $callback, true);
    }

    public function where(string $key, mixed $value): Builder
    {
        return $this->queryable(true)->where($key, $value);
    }
}
EOF

# ---------------------------------------------------------------------------
# 4. Write Dockerfile (bakes the patch into the image — no bind mount needed)
# ---------------------------------------------------------------------------
cat > Dockerfile << 'EOF'
FROM docker.io/jikanme/jikan-rest:latest

COPY RepositoryQuery.php /app/app/Support/RepositoryQuery.php
EOF

# ---------------------------------------------------------------------------
# 5. Write jikan-indexes.js / jikan-dedupe.js
#
#    These replace mongo-init.js. That file did two jobs: it created the app
#    user (obsolete — POSTGRES_USER is now the credential) and it built the
#    indexes (still required, but it can no longer run from
#    /docker-entrypoint-initdb.d, which is PostgreSQL-only now).
#
#    Index creation is applied by this script after the stack is healthy,
#    before seeding, so the unique mal_id index is in place first.
# ---------------------------------------------------------------------------
cat > jikan-indexes.js << 'EOF'
// Mirrors database/migrations/2022_12_04_210448_squash.php. Safe to re-run.
// Run with: mongosh "<uri>/jikan?authSource=admin" jikan-indexes.js
const d = db.getSiblingDB("jikan");
const fields = [
  "aired", "airing", "episodes", "members", "favorites", "popularity", "rank",
  "rating", "score", "scored_by", "status", "type", "source",
  "title", "title_english", "title_japanese", "title_synonyms",
  "demographics.mal_id", "explicit_genres.mal_id", "genres.mal_id",
  "licensors.mal_id", "producers.mal_id", "studios.mal_id", "themes.mal_id",
  "aired.from", "aired.to",
];

// FerretDB creates the collection implicitly on index creation, but a missing
// namespace during a restore can surface as an error; make it explicit.
if (!d.getCollectionNames().includes("anime")) {
  d.createCollection("anime");
}

fields.forEach(f => d.anime.createIndex({ [f]: 1 }, { name: f }));
try {
  d.anime.createIndex({ mal_id: 1 }, { name: "mal_id", unique: true });
} catch (e) {
  print("mal_id index failed, run jikan-dedupe.js first: " + e.codeName);
}
d.anime.createIndex(
  { title: "text", title_japanese: "text" },
  { name: "search", weights: { title: 50, title_japanese: 5 } }
);
print("anime indexes: " + d.anime.getIndexes().length);
EOF

cat > jikan-dedupe.js << 'EOF'
const d = db.getSiblingDB("jikan");
d.anime.aggregate([
  { $group: { _id: "$mal_id", ids: { $push: "$_id" }, n: { $sum: 1 } } },
  { $match: { n: { $gt: 1 } } }
], { allowDiskUse: true }).forEach(g => {
  g.ids.slice(1).forEach(id => d.anime.deleteOne({ _id: id }));
  print("mal_id " + g._id + ": removed " + (g.n - 1));
});
d.anime.createIndex({ mal_id: 1 }, { name: "mal_id", unique: true });
print("anime indexes: " + d.anime.getIndexes().length);
EOF

# ---------------------------------------------------------------------------
# 6. Write .env.compose
# ---------------------------------------------------------------------------
cat > .env.compose << 'EOF'
APP_DEBUG=false
LOG_LEVEL=info
APP_ENV=production
# Indexers self-call the API; must point at RoadRunner's port (8080), NOT the default port 80
APP_URL=http://127.0.0.1:8080
CACHING=true
CACHE_DRIVER=redis
REDIS_HOST=jikan_redis
REDIS_PASSWORD__FILE=/run/secrets/jikan_redis_password
DB_CONNECTION=mongodb
DB_HOST=jikan_ferretdb
DB_DATABASE=jikan
DB_ADMIN=admin
DB_USERNAME__FILE=/run/secrets/jikan_db_app_username
DB_PASSWORD__FILE=/run/secrets/jikan_db_app_password
SCOUT_DRIVER=typesense
SCOUT_QUEUE=false
TYPESENSE_HOST=jikan_typesense
TYPESENSE_PORT=8108
TYPESENSE_API_KEY__FILE=/run/secrets/jikan_typesense_api_key
CORS_MIDDLEWARE=true
MICROCACHING=true
MICROCACHING_EXPIRE=60
MAX_RESULTS_PER_PAGE=50
EOF

# ---------------------------------------------------------------------------
# 7. Write compose.yaml — jikan_rest joins BOTH the internal network (to talk
#    to its own database/redis/typesense) and the external shared network (so
#    aiometadata can reach it by container name).
#
#    NOTE: POSTGRES_DB must stay "postgres". DocumentDB depends on pg_cron,
#    which can only be installed into the postgres database.
# ---------------------------------------------------------------------------
cat > compose.yaml << EOF
secrets:
  jikan_db_username:       { file: ./secrets/db_username.txt }
  jikan_db_password:       { file: ./secrets/db_password.txt }
  jikan_db_app_username:   { file: ./secrets/db_app_username.txt }
  jikan_db_app_password:   { file: ./secrets/db_app_password.txt }
  jikan_redis_password:    { file: ./secrets/redis_password.txt }
  jikan_typesense_api_key: { file: ./secrets/typesense_api_key.txt }

networks:
  jikan_internal:
    driver: bridge
  shared:
    external: true
    name: $NET_NAME

services:
  jikan_rest:
    build:
      context: .
      dockerfile: Dockerfile
    container_name: jikan_rest
    hostname: jikan-rest-api
    user: "10001:10001"
    restart: unless-stopped
    env_file: [ .env.compose ]
    secrets: [ jikan_db_app_username, jikan_db_app_password, jikan_redis_password, jikan_typesense_api_key ]
    networks: [ jikan_internal, shared ]
    expose: [ 8080 ]
    healthcheck:
      test: ["CMD-SHELL", "wget --spider -q 'http://127.0.0.1:2114/health?plugin=http'"]
      interval: 10s
      timeout: 5s
      retries: 5
      start_period: 30s
    depends_on:
      jikan_ferretdb:  { condition: service_healthy }
      jikan_redis:     { condition: service_healthy }
      jikan_typesense: { condition: service_started }

  jikan_postgres:
    image: ghcr.io/ferretdb/postgres-documentdb:15-0.107.0-ferretdb-2.7.0
    container_name: jikan_postgres
    hostname: jikan_postgres
    restart: unless-stopped
    command: "-c shared_buffers=256MB -c max_connections=100"
    secrets: [ jikan_db_password ]
    networks: [ jikan_internal ]
    environment:
      POSTGRES_USER: jikan
      POSTGRES_PASSWORD_FILE: /run/secrets/jikan_db_password
      POSTGRES_DB: postgres
    volumes:
      - ./data/postgres:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U jikan -d postgres"]
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 120s

  jikan_ferretdb:
    image: ghcr.io/ferretdb/ferretdb:2.7.0
    container_name: jikan_ferretdb
    hostname: jikan_ferretdb
    restart: unless-stopped
    networks: [ jikan_internal ]
    env_file: [ ./secrets/ferretdb.env ]
    environment:
      FERRETDB_TELEMETRY: disable
    depends_on:
      jikan_postgres:
        condition: service_healthy

  jikan_redis:
    image: docker.io/redis:6-alpine
    container_name: jikan_redis
    hostname: jikan_redis
    restart: unless-stopped
    secrets: [ jikan_redis_password ]
    networks: [ jikan_internal ]
    command: ["/bin/sh", "-c", "redis-server --requirepass \"\$\$(cat /run/secrets/jikan_redis_password)\" --appendonly yes"]
    volumes:
      - ./data/redis:/data
    healthcheck:
      test: ["CMD-SHELL", "redis-cli -a \"\$\$(cat /run/secrets/jikan_redis_password)\" ping | grep -q PONG"]
      interval: 10s
      timeout: 5s
      retries: 5

  jikan_typesense:
    image: docker.io/typesense/typesense:0.24.1
    container_name: jikan_typesense
    hostname: jikan_typesense
    restart: unless-stopped
    entrypoint: /bin/sh
    secrets: [ jikan_typesense_api_key ]
    networks: [ jikan_internal ]
    command: ["-c", "TYPESENSE_API_KEY=\"\$\$(cat /run/secrets/jikan_typesense_api_key)\" /opt/typesense-server --data-dir /data"]
    volumes:
      - ./data/typesense:/data
EOF

mkdir -p data/postgres data/redis data/typesense

## FERRETDB: a WiredTiger data directory cannot be read by PostgreSQL. If one
## is present, stop before touching anything so the operator can dump it first.
if [ -d data/mongo ] && [ -n "$(ls -A data/mongo 2>/dev/null)" ]; then
  cat << 'MSG'
Found an existing MongoDB data directory at ./data/mongo.

PostgreSQL cannot read WiredTiger files, so this data must be exported first:

  1. Bring the old database up on its own (old compose block, or):
       docker run -d --name jikan_mongo_migrate -p 27017:27017 \
         -v "$PWD/data/mongo:/data/db" docker.io/mongo:4.4.18
  2. Dump it:
       docker run --rm --network host -v "$PWD:/dump" docker.io/mongo:4.4.18 \
         mongodump --uri "mongodb://<user>:<pass>@127.0.0.1:27017/jikan" --out /dump/dump
  3. Re-run this installer, then restore WITHOUT indexes:
       docker run --rm --network jikan_internal -v "$PWD:/dump" docker.io/mongo:6.0 \
         mongorestore --uri "mongodb://jikan:<pass>@jikan_ferretdb:27017/jikan?authSource=admin" \
         --noIndexRestore /dump/dump
  4. Apply indexes:
       docker run --rm --network jikan_internal -v "$PWD/jikan-indexes.js:/idx.js:ro" \
         docker.io/mongo:6.0 \
         mongosh "mongodb://jikan:<pass>@jikan_ferretdb:27017/jikan?authSource=admin" /idx.js

Indexes are skipped during restore because MongoDB 5.0+ dumps carry per-index
collation that FerretDB rejects, and text indexes must be version 2.
MSG
  exit 1
fi

# A container from the mongod-based install would otherwise linger as an orphan.
if docker container inspect jikan_mongo >/dev/null 2>&1; then
  echo "Removing the previous jikan_mongo container (its data dir is untouched)."
  docker rm -f jikan_mongo >/dev/null
fi

# ---------------------------------------------------------------------------
# 8. Build and start
# ---------------------------------------------------------------------------
echo
echo "Building and starting the Jikan stack..."
docker compose build jikan_rest
docker compose up -d --remove-orphans

echo
echo "Waiting for jikan_rest to become healthy..."
status="starting"
for i in $(seq 1 40); do
  status="$(docker inspect -f '{{.State.Health.Status}}' jikan_rest 2>/dev/null || echo starting)"
  [ "$status" = "healthy" ] && break
  sleep 5
done

if [ "$status" != "healthy" ]; then
  echo "jikan_rest did not report healthy yet — check 'docker compose logs jikan_rest'"
  echo "and 'docker compose logs jikan_postgres' if the API never started."
  exit 1
fi
echo "jikan_rest is healthy."

# ---------------------------------------------------------------------------
# 9. Provision the FerretDB application user, then apply indexes
#
#    POSTGRES_USER's role carries Postgres's 16-byte SCRAM salt, which the
#    MongoDB PHP driver rejects ("invalid salt length of 16"). A user created
#    through DocumentDB gets a 28-byte salt and authenticates correctly.
# ---------------------------------------------------------------------------
echo
JIKAN_DB_NET="$(docker inspect -f '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}}{{end}}' jikan_ferretdb)"
ADMIN_PW="$(cat secrets/db_password.txt)"
APP_USER="$(cat secrets/db_app_username.txt)"
APP_PW="$(cat secrets/db_app_password.txt)"

echo "Provisioning FerretDB application user..."
cat > /tmp/create-user.js <<EOF
const d = db.getSiblingDB("jikan");
const user = "$APP_USER", pwd = "$APP_PW";
try {
  d.createUser({
    user: user,
    pwd: pwd,
    roles: [
      { role: "clusterAdmin", db: "admin" },
      { role: "readWriteAnyDatabase", db: "admin" }
    ]
  });
  print("created user " + user);
} catch (e) {
  // Re-run: keep the stored password authoritative instead of rotating it.
  d.updateUser(user, { pwd: pwd });
  print("user " + user + " already exists; password resynced from secrets/");
}
EOF

docker run --rm --network "$JIKAN_DB_NET" -v /tmp/create-user.js:/c.js:ro \
  docker.io/mongo:6.0 \
  mongosh "mongodb://jikan:$ADMIN_PW@jikan_ferretdb:27017/admin?authSource=admin" --quiet /c.js

echo "Creating MongoDB indexes via FerretDB..."
docker run --rm --network "$JIKAN_DB_NET" -v "$PWD/jikan-indexes.js:/idx.js:ro" \
  docker.io/mongo:6.0 \
  mongosh "mongodb://$APP_USER:$APP_PW@jikan_ferretdb:27017/jikan?authSource=admin" /idx.js

# Verify with the PHP driver, not mongosh: mongosh tolerates the bad salt and
# is what masked the original failure.
echo "Verifying database access from jikan_rest..."
code="$(docker exec jikan_rest curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/v4/producers/441)" || code=000
if [ "$code" != "200" ]; then
  echo "API returned $code — check 'docker compose logs jikan_rest'."
  exit 1
fi
echo "Database access verified."

# ---------------------------------------------------------------------------
# 10. Kick off initial seeding in the background (producers alone scrapes
#     ~900 entries with a rate-limit delay, so none of this is instant —
#     it runs detached so this script can finish and print the summary).
# ---------------------------------------------------------------------------
echo
echo "Starting initial metadata seeding in the background (genres, producers,"
echo "current season, schedule) — this can take several minutes and continues"
echo "after this script exits."
docker exec -d jikan_rest sh -c '
  php artisan indexer:genres               >> /tmp/indexer-genres.log 2>&1
  php artisan indexer:producers            >> /tmp/indexer-producers.log 2>&1
  php artisan indexer:anime-current-season >> /tmp/indexer-season.log 2>&1
  php artisan indexer:anime-schedule       >> /tmp/indexer-schedule.log 2>&1
'

echo
echo "============================================================"
echo " Jikan is up on network '$NET_NAME' as container 'jikan_rest'."
echo
echo " Add this to aiometadata's .env:"
echo "   JIKAN_API_BASE=http://jikan_rest:8080/v4"
echo
echo " aiometadata's compose service must also join the '$NET_NAME'"
echo " network for that hostname to resolve."
echo
echo " Storage is FerretDB 2.7 on PostgreSQL 15 (ghcr.io/ferretdb/"
echo " postgres-documentdb). Inspect it with:"
echo "   docker exec -it jikan_ferretdb /ferretdb --help"
echo "   docker exec -it jikan_postgres psql -U jikan -d postgres"
echo
echo " Initial seeding (genres/producers/season/schedule) is running in the"
echo " background. Check progress with:"
echo "   docker exec jikan_rest tail -f /tmp/indexer-producers.log"
echo
echo " Full catalog (~30k anime, several hours) is NOT run automatically."
echo " Kick it off whenever you're ready with:"
echo "   docker exec -d jikan_rest sh -c 'php artisan indexer:anime --delay=1 >> /tmp/indexer-anime.log 2>&1'"
echo " Track it with:"
echo "   docker exec jikan_rest tail -f /tmp/indexer-anime.log"
echo "============================================================"
