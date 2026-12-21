sh <<'SH'
set -eu

echo "Looking for the running Nextcloud container..."
running=$(docker ps --format '{{.ID}} {{.Image}}')
matches=$(printf '%s\n' "$running" |
  awk '$2 ~ /(^|\/)nextcloud([:@]|$)/ {print $1}')
set -- $matches

if [ "$#" -ne 1 ]; then
  printf 'Expected one running Nextcloud container, found %s.\n' "$#" >&2
  exit 1
fi
container=$1
docker inspect --format 'Container: {{.Name}} ({{.Config.Image}})' "$container"

status=0
docker exec -it -u 0 "$container" /bin/sh -eu -c '
  export LC_ALL=C
  . /etc/os-release
  if [ "$ID" != ubuntu ] || [ "$VERSION_ID" != 24.04 ]; then
    echo "Expected Ubuntu 24.04 inside the container." >&2
    exit 1
  fi

  sources=/etc/apt/sources.list.d/ubuntu.sources
  # Ubuntu security fix for the PHP release of 17 Dec 2026 (noble-security, 21 Dec 2026).
  minimum=8.3.6-0ubuntu0.24.04.15
  if [ ! -r "$sources" ]; then
    printf "Cannot read Ubuntu APT sources: %s\n" "$sources" >&2
    exit 1
  fi
  if ! command -v apache2ctl >/dev/null 2>&1; then
    echo "Cannot find apache2ctl to verify the Apache configuration." >&2
    exit 1
  fi

  ubuntu_apt() {
    apt_command=$1
    shift
    "$apt_command" -o "Dir::Etc::sourcelist=$sources" \
      -o "Dir::Etc::sourceparts=-" "$@"
  }

  echo "Refreshing Ubuntu APT metadata..."
  ubuntu_apt apt-get -o APT::Update::Error-Mode=any \
    -o APT::Get::List-Cleanup=false update

  inventory=$(dpkg-query -W -f="\${db:Status-Status} \${source:Package} \${binary:Package} \${Version}\n")
  packages=$(printf "%s\n" "$inventory" |
    awk "\$1 == \"installed\" && \$2 == \"php8.3\" {print \$3, \$4}")
  if [ -z "$packages" ]; then
    echo "No installed PHP 8.3 core packages found." >&2
    exit 1
  fi

  set --
  pending=0
  printf "\n%-26s %-38s %s\n" "Package" "Installed" "Ubuntu target"
  while read -r package installed; do
    available=$(ubuntu_apt apt-cache madison "$package")
    versions=$(printf "%s\n" "$available" |
      awk -F "|" "\$3 ~ /[[:space:]]noble-(security|updates)\// {
        gsub(/[[:space:]]/, \"\", \$2); print \$2
      }")
    target=
    for version in $versions; do
      if [ -z "$target" ] || dpkg --compare-versions "$version" gt "$target"; then
        target=$version
      fi
    done
    if [ -z "$target" ] || ! dpkg --compare-versions "$target" ge "$minimum"; then
      printf "Ubuntu mirror does not offer %s %s yet (newest: %s). Try again later.\n" \
        "$package" "$minimum" "${target:-none}" >&2
      exit 4
    fi
    [ "$installed" = "$target" ] || pending=1
    printf "%-26s %-38s %s\n" "$package" "$installed" "$target"
    set -- "$@" "$package=$target"
  done <<EOF
$packages
EOF

  if [ "$pending" -eq 0 ]; then
    echo "All PHP 8.3 packages are already at the patched Ubuntu build."
    exit 5
  fi

  echo
  echo "Simulating the PHP package switch..."
  ubuntu_apt apt-get -s --allow-downgrades --only-upgrade --no-remove install "$@"

  # Ask until the answer is exactly yes or no. Pasted extra lines or a bare "y"
  # are ignored instead of silently cancelling.
  while :; do
    printf "\nInstall these Ubuntu packages and restart Nextcloud? [yes/no] "
    if ! IFS= read -r answer; then
      echo
      echo "Cancelled (no input). Only APT metadata was refreshed."
      exit 3
    fi
    case "$answer" in
      yes) break ;;
      no) echo "Cancelled. Only APT metadata was refreshed."; exit 3 ;;
      *) printf "Please type yes or no (ignored input: %.40s)\n" "$answer" ;;
    esac
  done

  # Fully unattended install: keep the existing config files (php.ini, Apache
  # module conf) without asking, no pagers, and no terminal input for dpkg/ucf.
  export DEBIAN_FRONTEND=noninteractive DEBCONF_NONINTERACTIVE_SEEN=true
  export UCF_FORCE_CONFFOLD=1 APT_LISTCHANGES_FRONTEND=none PAGER=cat
  ubuntu_apt apt-get -y -q --allow-downgrades --only-upgrade --no-remove \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    -o Dpkg::Use-Pty=0 install "$@" </dev/null

  for selection do
    package=${selection%%=*}
    expected=${selection#*=}
    actual=$(dpkg-query -W -f="\${Version}" "$package")
    if [ "$actual" != "$expected" ]; then
      printf "%s is at %s, expected %s.\n" "$package" "$actual" "$expected" >&2
      exit 1
    fi
  done

  apache2ctl configtest
  for file in /etc/apt/sources.list.d/ondrej-ubuntu-php*.sources \
              /etc/apt/sources.list.d/ondrej-ubuntu-php*.list; do
    [ -f "$file" ] || continue
    mv -- "$file" "$file.disabled"
    printf "Disabled PPA source: %s\n" "$file"
  done
' sh </dev/tty || status=$?

case "$status" in
  0) ;;
  3) exit 0 ;;
  4) echo "Patch not on the Ubuntu mirror yet. Nothing changed. Docker restart skipped." >&2
     exit 4 ;;
  5) echo "Already patched. Docker restart skipped."
     exit 0 ;;
  *) printf 'Updater exited with status %s. Docker restart skipped.\n' "$status" >&2
     exit "$status" ;;
esac

echo "Restarting Nextcloud..."
docker restart "$container" >/dev/null
docker exec "$container" dpkg-query -W php8.3-cli libapache2-mod-php8.3
SH
