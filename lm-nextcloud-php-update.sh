sh <<'SH'
set -eu
# Patch PHP on a compose-built Nextcloud (official nextcloud:*-apache base + local layers)
# by rebuilding on the official image that carries the fixed PHP. Official images only.
# PHP security release 17 Dec 2026: 8.5.14 (official image: nextcloud:34.0.7-apache).

dir=${NEXTCLOUD_DIR:-/srv/docker/nextcloud}
app_svc=${APP_SERVICE:-app2}
cron_svc=${CRON_SERVICE:-cron2}
db_svc=${DB_SERVICE:-db2}
target=${TARGET_IMAGE:-nextcloud:34.0.7-apache}
want_php=${WANT_PHP:-8.5.14}
ts=$(date +%Y%m%d-%H%M%S)

ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }
svc_id() {
  docker ps -aq --filter "label=com.docker.compose.project.working_dir=$dir" \
    --filter "label=com.docker.compose.service=$1" | head -n1
}
img_env() { docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" | sed -n "s/^$2=//p"; }
nc_status() { docker exec -u www-data "$1" php occ status --output=json 2>/dev/null || true; }

cd "$dir"
[ -f dockerfile ] || { echo "No $dir/dockerfile found." >&2; exit 1; }
if docker compose version >/dev/null 2>&1; then dc="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then dc=docker-compose
else echo "No docker compose CLI found." >&2; exit 1; fi

app=$(svc_id "$app_svc"); cron=$(svc_id "$cron_svc"); db=$(svc_id "$db_svc")
[ -n "$app" ] && [ -n "$cron" ] && [ -n "$db" ] ||
  { echo "Could not find $app_svc / $cron_svc / $db_svc containers for $dir." >&2; exit 1; }
project=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$app")
app_img=$(docker inspect -f '{{.Config.Image}}' "$app"); app_img=${app_img%%:*}
cron_img=$(docker inspect -f '{{.Config.Image}}' "$cron"); cron_img=${cron_img%%:*}

from=$(awk 'toupper($1) == "FROM" {print $2; exit}' dockerfile)
# Accept nextcloud:x.y.z-apache with or without the docker.io/ and library/ prefixes.
from_base=${from#docker.io/}; from_base=${from_base#library/}
case "$from_base" in
  nextcloud:[0-9]*.[0-9]*.[0-9]*-apache) ;;
  *) printf 'dockerfile FROM is "%s"; expected nextcloud:<x.y.z>-apache. Not touching it.\n' "$from" >&2
     exit 1 ;;
esac
# Keep the same reference style in the new FROM line.
from_prefix=${from%"$from_base"}
target_ref=$from_prefix$target
cur_major=${from_base#nextcloud:}; cur_major=${cur_major%%.*}
tgt_major=${target#nextcloud:}; tgt_major=${tgt_major%%.*}
[ "$cur_major" = "$tgt_major" ] ||
  { echo "Target $target is not the same Nextcloud major as $from. Refusing." >&2; exit 1; }

cur_php=$(docker exec "$app" php -r 'echo PHP_VERSION;')
cur_nc=$(docker exec "$app" php -r 'include "/var/www/html/version.php"; echo $OC_VersionString;')
printf 'Project: %s (%s)\nCurrent: base %s, PHP %s, Nextcloud %s\n' "$project" "$dir" "$from" "$cur_php" "$cur_nc"
if ver_ge "$cur_php" "$want_php"; then
  echo "PHP is already $cur_php (>= $want_php). Nothing to do."
  exit 0
fi

echo "Pulling official $target ..."
docker pull -q "$target" >/dev/null
new_php=$(img_env "$target" PHP_VERSION); new_nc=$(img_env "$target" NEXTCLOUD_VERSION)
printf 'Target:  base %s, PHP %s, Nextcloud %s\n' "$target" "$new_php" "$new_nc"
ver_ge "$new_php" "$want_php" ||
  { echo "Official $target still has PHP $new_php (< $want_php). Not published yet; nothing changed." >&2; exit 4; }
ver_ge "$new_nc" "$cur_nc" ||
  { echo "Target Nextcloud $new_nc is older than installed $cur_nc. Downgrade refused." >&2; exit 1; }

datadir=$(docker exec -u www-data "$app" php occ config:system:get datadirectory 2>/dev/null || echo /var/www/html/data)
backup=$dir/backup-php$want_php-$ts
cat <<EOF

Plan:
  1. Backup to $backup
     (database dump, dockerfile, compose file, Nextcloud code+config without the data dir $datadir,
      old images tagged $app_img:before-php$want_php-$ts and $cron_img:before-php$want_php-$ts)
  2. dockerfile: FROM $from  ->  FROM $target_ref   (your other build steps stay)
  3. Stop $cron_svc, rebuild $app_svc and $cron_svc
  4. Recreate $app_svc (Nextcloud entrypoint upgrades $cur_nc -> $new_nc in maintenance mode), then $cron_svc
     Docker compose REPLACES the two $app_svc/$cron_svc containers (no data in them; old images kept).
EOF
while :; do
  printf "\nBack up, rebuild and restart Nextcloud now? [yes/no] "
  if ! IFS= read -r answer </dev/tty; then echo; echo "Cancelled (no input). Nothing changed."; exit 3; fi
  case "$answer" in
    yes) break ;;
    no) echo "Cancelled. Nothing changed."; exit 3 ;;
    *) printf "Please type yes or no (ignored input: %.40s)\n" "$answer" ;;
  esac
done

mkdir -p "$backup"
cp -p dockerfile docker-compose.yml "$backup"/
# Dump only the Nextcloud database (no mysql.* system tables, no routines: Nextcloud has none).
dbname=$(docker exec -u www-data "$app" php occ config:system:get dbname 2>/dev/null || true)
echo "Dumping Nextcloud database ${dbname:-?}..."
docker exec -e NCDB="$dbname" "$db" sh -c '
  dump=$(command -v mariadb-dump || command -v mysqldump)
  rootpw=${MARIADB_ROOT_PASSWORD:-${MYSQL_ROOT_PASSWORD:-}}
  name=${NCDB:-${MARIADB_DATABASE:-$MYSQL_DATABASE}}
  if [ -n "$rootpw" ]; then
    MYSQL_PWD=$rootpw exec "$dump" -uroot --single-transaction --databases "$name"
  else
    MYSQL_PWD=${MARIADB_PASSWORD:-$MYSQL_PASSWORD} exec "$dump" -u"${MARIADB_USER:-$MYSQL_USER}" \
      --single-transaction --databases "$name"
  fi' > "$backup/db.sql" ||
  { echo "Database dump failed. Stopping; nothing else changed (backup folder: $backup)." >&2; exit 1; }
tail -n1 "$backup/db.sql" | grep -q "Dump completed" ||
  { echo "Database dump looks incomplete ($backup/db.sql). Stopping, nothing else changed." >&2; exit 1; }
echo "Archiving Nextcloud code and config (without data dir)..."
src=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/www/html"}}{{.Source}}{{end}}{{end}}' "$app")
case "$datadir" in /var/www/html/*) excl="--exclude=./${datadir#/var/www/html/}" ;; *) excl= ;; esac
tar -C "$src" $excl -czf "$backup/nextcloud-code.tgz" .
docker tag "$(docker inspect -f '{{.Image}}' "$app")" "$app_img:before-php$want_php-$ts"
docker tag "$(docker inspect -f '{{.Image}}' "$cron")" "$cron_img:before-php$want_php-$ts"
cat > "$backup/rollback.sh" <<EOF
#!/bin/sh
# Roll back to $from / PHP $cur_php / Nextcloud $cur_nc (restores code + database from this backup).
set -eu
cd "$dir"
$dc -p "$project" stop $cron_svc $app_svc
cp -p "$backup/dockerfile" "$dir/dockerfile"
docker tag "$app_img:before-php$want_php-$ts" "$app_img:latest"
docker tag "$cron_img:before-php$want_php-$ts" "$cron_img:latest"
tar -C "$src" -xzf "$backup/nextcloud-code.tgz"
docker exec -i "$db" sh -c 'p=\${MARIADB_ROOT_PASSWORD:-\${MYSQL_ROOT_PASSWORD:-}}; c=\$(command -v mariadb || command -v mysql); if [ -n "\$p" ]; then MYSQL_PWD=\$p exec "\$c" -uroot; else MYSQL_PWD=\${MARIADB_PASSWORD:-\$MYSQL_PASSWORD} exec "\$c" -u"\${MARIADB_USER:-\$MYSQL_USER}" "\${MARIADB_DATABASE:-\$MYSQL_DATABASE}"; fi' < "$backup/db.sql"
$dc -p "$project" up -d --no-deps --no-build $app_svc $cron_svc
EOF
chmod 700 "$backup" "$backup/rollback.sh"; chmod 600 "$backup/db.sql"
echo "Backup done: $backup"

awk -v t="$target_ref" 'done == 0 && toupper($1) == "FROM" {$2 = t; done = 1} {print}' "$backup/dockerfile" > dockerfile
grep -n -i '^FROM' dockerfile

restore_and_fail() {
  printf '%s\nRestoring dockerfile and starting %s again.\n' "$1" "$cron_svc" >&2
  cp -p "$backup/dockerfile" dockerfile
  docker start "$cron" >/dev/null 2>&1 || true
  exit 1
}

docker stop "$cron" >/dev/null
echo "Building $app_svc and $cron_svc on $target ..."
$dc -p "$project" build --pull "$app_svc" "$cron_svc" || restore_and_fail "Build failed. Old containers untouched."
built_php=$(docker run --rm --entrypoint php "$app_img" -r 'echo PHP_VERSION;')
ver_ge "$built_php" "$want_php" || restore_and_fail "Built image has PHP $built_php (< $want_php)."

echo "Recreating $app_svc (Nextcloud upgrade runs on start)..."
$dc -p "$project" up -d --no-deps --no-build "$app_svc"
app=$(svc_id "$app_svc")
i=0; ok=0
while [ $i -lt 120 ]; do
  [ "$(docker inspect -f '{{.State.Running}}' "$app")" = true ] || break
  st=$(nc_status "$app")
  case "$st" in
    *"\"versionstring\":\"$new_nc\""*"\"maintenance\":false"*"\"needsDbUpgrade\":false"*) ok=1; break ;;
  esac
  sleep 5; i=$((i + 1))
done
if [ "$ok" -ne 1 ]; then
  docker logs --tail 40 "$app" >&2
  echo "Nextcloud did not come back healthy within 10 minutes. $cron_svc left stopped." >&2
  echo "Check the log above. Rollback: sh $backup/rollback.sh" >&2
  exit 1
fi
$dc -p "$project" up -d --no-deps --no-build "$cron_svc"
cron=$(svc_id "$cron_svc")

echo
for c in "$app" "$cron"; do
  printf '%-24s PHP %s\n' "$(docker inspect -f '{{.Name}}' "$c")" "$(docker exec "$c" php -r 'echo PHP_VERSION;')"
done
nc_status "$app"; echo
port=$(docker port "$app" 80/tcp 2>/dev/null | head -n1 | sed 's/.*://')
if [ -n "$port" ] && command -v curl >/dev/null 2>&1; then
  curl -s -o /dev/null -w "status.php HTTP %{http_code}\n" "http://127.0.0.1:$port/status.php" || true
fi
echo "Done. Backup and rollback: $backup (sh $backup/rollback.sh)"
SH
