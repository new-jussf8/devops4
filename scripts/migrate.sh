#!/usr/bin/env bash
set +x
set -Eeuo pipefail
umask 077

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

state_dir="$HOME/.local/state/prz4-mattermost"
install -d -m 700 "$state_dir"
exec 9>"$state_dir/lock"
flock -n 9 || { echo 'Another migration process holds the lock.'; exit 1; }
run_dir=$(mktemp -d "$state_dir/run.XXXXXXXX")
exec 2>>"$run_dir/errors.log"

legacy=(docker compose -f legacy/docker-compose.yml)
prod=(docker compose -f docker-compose.prod.yml)
network=prz4-mattermost-bridge
pgloader_image=mattermost/mattermost-pgloader:latest
migration_assist_asset=migration-assist-Linux-x86_64.tar.gz
migration_assist_sha=d17e41e38762e79c17324da0dd10dcb9fd0755d97fecd5315bfabbb295b7211b
prepared="$state_dir/.migration_prepared"
completed="$state_dir/.migration_completed"
final_tag=12.0.1
base_url=http://127.0.0.1:8065
stage=preflight

trap 'status=$?; if (( status != 0 )); then printf "Failed at %s. Private diagnostics: %s\n" "$stage" "$run_dir"; fi' EXIT

die() {
    printf '%s\n' "$1"
    exit 1
}

require_password() {
    local name=$1
    [[ ${!name:-} =~ ^[0-9a-f]{48}$ ]] || die "Set $name using openssl rand -hex 24."
}

checkpoint() {
    printf '%s\n' "$run_dir" > "$1.tmp"
    mv -f -- "$1.tmp" "$1"
}

pg() {
    local database=$1
    shift
    "${prod[@]}" exec -T db-postgres sh -c '
        export PGPASSWORD="$POSTGRES_PASSWORD"
        exec psql -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -U mmuser "$@"
    ' sh -d "$database" "$@"
}

mysql_query() {
    MYSQL_PWD="$DB_MYSQL_APP_PASSWORD" docker exec --env MYSQL_PWD "$mysql_id" \
        mysql --protocol=tcp -h 127.0.0.1 -u mmuser --default-character-set=utf8mb4 \
        --batch --skip-column-names --raw mattermost -e "$1"
}

mysql_posts() {
    mysql_query "SELECT p.Id, HEX(COALESCE(p.Message, ''))
      FROM Posts p JOIN Channels c ON p.ChannelId = c.Id
      WHERE c.Name = 'prz4-private' AND c.Type = 'P' AND p.DeleteAt = 0
      ORDER BY BINARY p.Id"
}

verify_posts() {
    pg mattermost -AtF $'\t' -c "SELECT p.id, upper(encode(convert_to(coalesce(p.message, ''), 'UTF8'), 'hex'))
      FROM public.posts p JOIN public.channels c ON p.channelid = c.id
      WHERE c.name = 'prz4-private' AND c.type = 'P' AND p.deleteat = 0
      ORDER BY p.id COLLATE \"C\"" > "$run_dir/posts.after"
    cmp -s "$state_dir/posts.before" "$run_dir/posts.after" \
        || die 'Private-channel post IDs or text differ from the MySQL baseline.'
    printf 'Verified %s private-channel posts by ID and text.\n' "$(wc -l < "$run_dir/posts.after")"
}

wait_for_http() {
    local attempt response
    for ((attempt = 0; attempt < 100; attempt++)); do
        if response=$(curl --noproxy '*' --fail --silent --max-time 3 \
            "$base_url/api/v4/system/ping") && python3 -c \
            'import json, sys; sys.exit(json.load(sys.stdin).get("status") != "OK")' <<< "$response"; then
            return 0
        fi
        sleep 3
    done
    "${prod[@]}" logs --no-color --tail 100 mattermost > "$run_dir/mattermost.log" 2>&1 || true
    die 'Mattermost ping did not return status OK.'
}

verify_web() {
    local code
    wait_for_http
    code=$(curl --noproxy '*' --fail --silent --show-error --location --max-time 10 \
        --output /dev/null --write-out '%{http_code}' "$base_url/")
    [[ $code == 200 ]] || die "Unexpected HTTP status for web UI: $code"
    printf 'Mattermost %s: web UI HTTP %s, API ping OK.\n' "$final_tag" "$code"
}

run_migration_tool() {
    local name=$1
    shift
    docker run --rm --name "$name" --network "$network" \
        --user "$(id -u):$(id -g)" --env HOME=/tmp --workdir /tmp \
        --mount "type=bind,source=$run_dir,target=/lab,readonly" \
        "$pgloader_image" "$@"
}

backup_source() {
    local directory volume
    MYSQL_PWD="$DB_MYSQL_ROOT_PASSWORD" docker exec --env MYSQL_PWD "$mysql_id" \
        mysqldump --single-transaction --quick --no-tablespaces --set-gtid-purged=OFF \
        --default-character-set=utf8mb4 -u root --databases mattermost \
        > "$run_dir/mattermost_mysql.sql.part"
    [[ -s $run_dir/mattermost_mysql.sql.part ]] || die 'MySQL dump is empty.'
    mv -- "$run_dir/mattermost_mysql.sql.part" "$run_dir/mattermost_mysql.sql"

    for directory in data config; do
        volume=$(docker inspect -f "{{range .Mounts}}{{if eq .Destination \"/mattermost/$directory\"}}{{.Name}}{{end}}{{end}}" "$app_id")
        [[ -n $volume ]] || die "Missing Mattermost volume for $directory."
        docker run --rm --network none \
            --mount "type=volume,source=$volume,target=/data,readonly" \
            --entrypoint tar postgres:15-alpine -C /data -czf - . \
            > "$run_dir/mattermost_$directory.tar.gz.part"
        gzip -t -- "$run_dir/mattermost_$directory.tar.gz.part"
        mv -- "$run_dir/mattermost_$directory.tar.gz.part" "$run_dir/mattermost_$directory.tar.gz"
    done
    (cd -- "$run_dir" && sha256sum mattermost_mysql.sql mattermost_{data,config}.tar.gz > SHA256SUMS)
    printf 'Backup saved on the runner: %s\n' "$run_dir"
}

upgrade_mysql_schema() {
    local tag
    for tag in 9.11.18 10.11.27; do
        if [[ ! -f $state_dir/mysql-$tag ]]; then
            printf 'Upgrade MySQL schema with Mattermost %s.\n' "$tag"
            LEGACY_MATTERMOST_TAG="$tag" "${legacy[@]}" run -T --rm --no-deps \
                --name prz4-mattermost-schema --entrypoint /mattermost/bin/mattermost \
                mattermost db migrate > "$run_dir/mysql-schema-$tag.log" 2>&1
            checkpoint "$state_dir/mysql-$tag"
        fi
    done
}

copy_database() {
    local mysql_dsn pg_dsn pass source_count stage_count table mysql_count pg_count
    mysql_dsn="mmuser:$DB_MYSQL_APP_PASSWORD@tcp(mattermost-mysql:3306)/mattermost"
    pg_dsn="postgres://mmuser:$DB_POSTGRES_PASSWORD@db-postgres:5432/mattermost?sslmode=disable"

    curl -fsSL --retry 3 \
        "https://github.com/mattermost/migration-assist/releases/download/v0.8/$migration_assist_asset" \
        -o "$run_dir/$migration_assist_asset"
    (cd -- "$run_dir" && printf '%s  %s\n' "$migration_assist_sha" "$migration_assist_asset" | sha256sum -c -)
    tar -xzf "$run_dir/$migration_assist_asset" -C "$run_dir"
    test -x "$run_dir/migration-assist"
    run_migration_tool prz4-migration-assist /lab/migration-assist mysql "$mysql_dsn" \
        > "$run_dir/mysql-readiness.log" 2>&1

    # Exercise include drop on a database reserved for the exercise.
    if [[ $(pg postgres -Atc "SELECT count(*) FROM pg_database WHERE datname = 'mattermost_rehearsal'") == 0 ]]; then
        pg postgres -qc 'CREATE DATABASE mattermost_rehearsal'
    fi
    cat > "$run_dir/rehearsal.load" <<EOF
LOAD DATABASE
  FROM mysql://mmuser:$DB_MYSQL_APP_PASSWORD@mattermost-mysql:3306/mattermost
  INTO postgresql://mmuser:$DB_POSTGRES_PASSWORD@db-postgres:5432/mattermost_rehearsal?sslmode=disable
  WITH include drop, create tables, create no indexes, no foreign keys
  INCLUDING ONLY TABLE NAMES MATCHING 'Posts';
EOF
    source_count=$(mysql_query 'SELECT COUNT(*) FROM Posts')
    for pass in 1 2; do
        run_migration_tool prz4-pgloader pgloader --on-error-stop /lab/rehearsal.load \
            > "$run_dir/pgloader-rehearsal-$pass.log" 2>&1
        stage_count=$(pg mattermost_rehearsal -Atc 'SELECT COUNT(*) FROM mattermost.posts')
        [[ $stage_count == "$source_count" ]] || die 'Rehearsal and MySQL post counts differ.'
        printf 'include drop rehearsal %s/2: %s posts.\n' "$pass" "$stage_count"
    done

    # The target can only be recreated before the prepared checkpoint.
    pg postgres -qc 'DROP DATABASE IF EXISTS mattermost'
    pg postgres -qc 'CREATE DATABASE mattermost'
    pg mattermost -qc 'ALTER SCHEMA public OWNER TO mmuser'
    run_migration_tool prz4-migration-assist /lab/migration-assist postgres "$pg_dsn" \
        --run-migrations --mattermost-version=10.11.27 > "$run_dir/postgres-schema.log" 2>&1
    run_migration_tool prz4-migration-assist /lab/migration-assist pgloader \
        --mysql="$mysql_dsn" --postgres="$pg_dsn" --remove-null-chars \
        > "$run_dir/migration.load" 2> "$run_dir/pgloader-config.log"
    run_migration_tool prz4-pgloader pgloader --on-error-stop /lab/migration.load \
        > "$run_dir/pgloader.log" 2>&1
    run_migration_tool prz4-migration-assist /lab/migration-assist \
        postgres post-migrate --create-indexes "$pg_dsn" > "$run_dir/postgres-indexes.log" 2>&1

    for table in Posts Users Teams Channels ChannelMembers FileInfo; do
        mysql_count=$(mysql_query "SELECT COUNT(*) FROM $table")
        pg_count=$(pg mattermost -Atc "SELECT COUNT(*) FROM public.${table,,}")
        [[ $mysql_count == "$pg_count" ]] || die "MySQL and PostgreSQL row counts differ for $table."
        printf '%s: %s rows match.\n' "$table" "$pg_count"
    done
    verify_posts
    pg postgres -qc 'DROP DATABASE mattermost_rehearsal'
    checkpoint "$prepared"
}

require_password DB_POSTGRES_PASSWORD
docker info >/dev/null
docker volume inspect prz4-mattermost-data >/dev/null || die 'Create the shared volume before running the workflow.'

if [[ -f $completed ]]; then
    echo '.migration_completed found. Skipping backup, pgloader and intermediate upgrades.'
else
    if [[ ! -f $prepared ]]; then
        stage=backup
        require_password DB_MYSQL_ROOT_PASSWORD
        require_password DB_MYSQL_APP_PASSWORD
        mysql_id=$("${legacy[@]}" ps -aq mattermost-mysql)
        [[ -n $mysql_id ]] || die 'Start the legacy stack and seed data before migrating.'
        app_id=$("${legacy[@]}" ps -aq mattermost)
        [[ -n $app_id ]] || die 'The legacy Mattermost container is missing.'
        app_image=$(docker inspect -f '{{.Config.Image}}' "$app_id")
        [[ $app_image == mattermost/mattermost-team-edition:9.5.14 ]] \
            || die 'Found an upgraded app without a checkpoint. Inspect the runner state before retrying.'
        "${legacy[@]}" stop mattermost
        for container in prz4-pgloader prz4-migration-assist prz4-mattermost-schema; do
            if docker container inspect "$container" >/dev/null 2>&1; then
                docker rm -f "$container" >/dev/null
            fi
        done
        "${legacy[@]}" start --wait --wait-timeout 190 mattermost-mysql
        mysql_query 'SELECT 1' > /dev/null
        mysql_posts > "$run_dir/posts.mysql"
        [[ $(wc -l < "$run_dir/posts.mysql") -ge 3 ]] \
            || die 'Create at least 3 posts in the private channel with URL slug prz4-private.'
        if [[ -f $state_dir/posts.before ]]; then
            cmp -s "$state_dir/posts.before" "$run_dir/posts.mysql" \
                || die 'Legacy posts have changed since the first backup attempt.'
        fi
        backup_source
        cp -- "$run_dir/posts.mysql" "$state_dir/posts.before.tmp"
        mv -f -- "$state_dir/posts.before.tmp" "$state_dir/posts.before"

        stage=mysql-schema
        upgrade_mysql_schema
        stage=postgres-copy
        "${prod[@]}" up -d --wait --wait-timeout 190 db-postgres
        copy_database
    else
        echo '.migration_prepared found. Resuming the deploy with the transferred database.'
    fi

    stage=intermediate-deploy
    "${prod[@]}" up -d --wait --wait-timeout 190 db-postgres
    verify_posts
    for tag in 10.11.27 11.7.17; do
        if [[ ! -f $state_dir/postgres-$tag ]]; then
            printf 'Start Mattermost %s on PostgreSQL.\n' "$tag"
            MATTERMOST_TAG="$tag" "${prod[@]}" up -d mattermost
            wait_for_http
            checkpoint "$state_dir/postgres-$tag"
        fi
    done

    stage=final-deploy
    MATTERMOST_TAG="$final_tag" "${prod[@]}" up -d mattermost
    verify_web
    verify_posts
    checkpoint "$completed"
fi

stage=cleanup-and-health
"${prod[@]}" up -d --wait --wait-timeout 190 db-postgres
pg mattermost -Atc 'SELECT count(*) FROM public.posts' >/dev/null
MATTERMOST_TAG="$final_tag" "${prod[@]}" up -d --remove-orphans
verify_web
[[ -z $(docker ps -aq --filter label=com.docker.compose.project=prz4-mattermost \
    --filter label=com.docker.compose.service=mattermost-mysql) ]] \
    || die 'The legacy MySQL container still exists.'
"${prod[@]}" ps
