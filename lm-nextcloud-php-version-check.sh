sh <<'SH'
set -eu
# READ-ONLY: PHP / Nextcloud version check for the compose Nextcloud. Changes nothing.
dir=${NEXTCLOUD_DIR:-/srv/docker/nextcloud}
want_php=${WANT_PHP:-8.5.14}
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }

failed=0
for svc in ${APP_SERVICE:-app2} ${CRON_SERVICE:-cron2}; do
  c=$(docker ps -q --filter "label=com.docker.compose.project.working_dir=$dir" \
      --filter "label=com.docker.compose.service=$svc" | head -n1)
  if [ -z "$c" ]; then echo "$svc: not running"; failed=1; continue; fi
  php=$(docker exec "$c" php -r 'echo PHP_VERSION;')
  nc=$(docker exec "$c" php -r 'include "/var/www/html/version.php"; echo $OC_VersionString;')
  printf '%-24s image %-18s PHP %-8s Nextcloud %s\n' "$(docker inspect -f '{{.Name}}' "$c")" \
    "$(docker inspect -f '{{.Config.Image}}' "$c")" "$php" "$nc"
  ver_ge "$php" "$want_php" || failed=1
  [ "$svc" = "${APP_SERVICE:-app2}" ] && app=$c
done
printf 'dockerfile: %s\n' "$(grep -i -m1 '^FROM' "$dir/dockerfile")"
if [ -n "${app:-}" ]; then
  printf 'occ status: '; docker exec -u www-data "$app" php occ status --output=json || failed=1; echo
fi
if [ "$failed" -ne 0 ]; then
  echo "FAIL: PHP below $want_php or a Nextcloud container is not running." >&2
  exit 1
fi
echo "PASS: Nextcloud app and cron run PHP >= $want_php (PHP security release 17 Dec 2026)."
SH
