sh <<'SH'
set -eu

running=$(docker ps --format '{{.ID}} {{.Image}}')
set -- $(printf '%s\n' "$running" |
  awk '$2 ~ /(^|\/)nextcloud([:@]|$)/ {print $1}')

if [ "$#" -ne 1 ]; then
  printf 'Expected one running Nextcloud container, found %s.\n' "$#" >&2
  exit 1
fi
container=$1
docker inspect --format 'Container: {{.Name}} ({{.Config.Image}})' "$container"

docker exec "$container" sh -eu -c '
  minimum=8.3.6-0ubuntu0.24.04.15
  required_cves="CVE-2026-128988 CVE-2026-151070 CVE-2026-151083 CVE-2026-151113 CVE-2026-150630"
  inventory=$(dpkg-query -W -f="\${db:Status-Status} \${source:Package} \${binary:Package} \${Version}\n")
  packages=$(printf "%s\n" "$inventory" |
    awk "\$1 == \"installed\" && \$2 == \"php8.3\" {print \$3, \$4}")
  [ -n "$packages" ] || { echo "No installed PHP 8.3 core packages found." >&2; exit 1; }

  failed=0
  while read -r package version; do
    printf "%-28s %s\n" "$package" "$version"
    case "$version" in
      *deb.sury.org*) failed=1 ;;
      *ubuntu*) dpkg --compare-versions "$version" ge "$minimum" || failed=1 ;;
      *) failed=1 ;;
    esac
  done <<EOF
$packages
EOF

  printf "\nAPT policy (cached):\n"
  apt-cache policy php8.3-cli libapache2-mod-php8.3

  printf "\nApache PHP module:\n"
  apache2ctl -M | awk "/php_module/ {print; found=1} END {if (!found) exit 1}"

  printf "\nInstalled changelog CVE check:\n"
  doc=/usr/share/doc/php8.3-common/changelog.Debian.gz
  if [ -r "$doc" ]; then
    for cve in $required_cves; do
      if zcat "$doc" | grep -q -- "$cve"; then
        printf "  fixed    %s\n" "$cve"
      else
        printf "  MISSING  %s\n" "$cve"; failed=1
      fi
    done
  else
    echo "  $doc not present (docs excluded in image); version check only."
  fi

  if [ "$failed" -ne 0 ]; then
    echo "FAIL: At least one PHP core package is below $minimum, non-Ubuntu, or a CVE is missing." >&2
    exit 1
  fi
  echo "PASS: All installed PHP 8.3 core packages are at the Dec 2026 Ubuntu security fix ($minimum)."
'
SH
