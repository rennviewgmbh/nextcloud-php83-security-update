# nextcloud-php83-security-update

Patch PHP 8.3 inside a running Nextcloud Docker container based on **Ubuntu 24.04 (noble)**,
using **official Ubuntu packages only** (`noble-security` / `noble-updates`).

Target: Ubuntu security fix `php8.3 8.3.6-0ubuntu0.24.04.15` (published 21 Dec 2026), which
backports the fixes of the PHP security release of 17 Dec 2026 (upstream 8.3.38, 15 CVEs).
`php -v` still shows 8.3.6; that is normal for Ubuntu backports.

Run both scripts **as root on the Docker host**. They find the one running container whose
image is named `nextcloud` and work inside it with `docker exec`. Nothing outside the PHP
packages in the container is changed.

| Script | What it does |
|---|---|
| `nextcloud-php83-version-check-15.sh` | Read-only. Lists the php8.3 packages and the Apache PHP module, and checks the installed changelog for the key CVEs. PASS only at `.15` or newer. |
| `nextcloud-php83-update-15.sh` | Refreshes Ubuntu APT metadata, shows the package plan and a dry run, asks `yes/no`, installs the Ubuntu packages, verifies the versions, runs `apache2ctl configtest`, restarts the same container. |

## Usage

```sh
git clone https://github.com/rennviewgmbh/nextcloud-php83-security-update.git
cd nextcloud-php83-security-update
sh nextcloud-php83-version-check-15.sh   # before: FAIL while still on .14
sh nextcloud-php83-update-15.sh          # check the .14 -> .15 plan, type: yes
sh nextcloud-php83-version-check-15.sh   # after: PASS
```

Back up the Nextcloud database and config first.

## Update script exit codes

| Code | Meaning |
|---|---|
| 0 | Installed and container restarted |
| 3 | Cancelled at the prompt (nothing installed) |
| 4 | Ubuntu mirror does not offer the fix yet (nothing changed) |
| 5 | Already patched (no restart) |
| other | Error, Docker restart skipped |

Packages installed inside a container are lost if it is recreated from its image.
Re-run the update script after a recreate.

## Compose-built Nextcloud on the official image (e.g. lm-dockerhost)

For hosts where Nextcloud runs from a local `dockerfile` built `FROM nextcloud:<x.y.z>-apache`
(PHP compiled into the official image, so apt cannot patch it). The fix is a rebuild on the
official image that carries the patched PHP: `nextcloud:34.0.7-apache` (PHP 8.5.14).

| Script | What it does |
|---|---|
| `lm-nextcloud-php-version-check.sh` | Read-only. PHP and Nextcloud version of app and cron, dockerfile FROM, `occ status`. PASS at PHP >= 8.5.14. |
| `lm-nextcloud-php-update.sh` | Backs up (DB dump, code+config without data dir, dockerfile, compose file, old images tagged), switches `FROM` to the official target, rebuilds app/cron, recreates app (Nextcloud upgrades itself), then cron. Writes `rollback.sh` into the backup folder. Asks yes/no first. |

Defaults: `NEXTCLOUD_DIR=/srv/docker/nextcloud`, services `app2` / `cron2` / `db2`,
`TARGET_IMAGE=nextcloud:34.0.7-apache`, `WANT_PHP=8.5.14` (all overridable via env).
Note: docker compose replaces the app/cron containers (stateless); old images are kept as rollback tags.
