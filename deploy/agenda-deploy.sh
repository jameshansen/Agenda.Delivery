#!/bin/sh
# Installs the code that GitHub Actions staged in the deploy user's home into /opt/agenda,
# then restarts the service, as deploy/install.sh does for a new install.
#
# Install once on the server, as root, from a checkout of this repository:
#   install -m 755 -o root -g root deploy/agenda-deploy.sh /usr/local/sbin/agenda-deploy
# and let the deploy user run only this script with sudo (see /etc/sudoers.d/agenda-deploy
# in the pull request that added this file). The deploy user's name is kept off the repository.
#
# This copy runs as root and is never updated by a deploy, so a change to it is installed by
# hand. Everything root-owned outside /opt/agenda (the systemd unit, the php-fpm pool, the
# Caddyfile, the WhatsApp bridge's packages) is also left for a person to install; when the
# repository's copy differs, this script says so.
set -eu

# The deploy user is whoever ran this through sudo, so its name never has to be written here.
DEPLOY_USER=${SUDO_USER:-}
case "$DEPLOY_USER" in
  ""|root) echo "Run this through sudo as the deploy user" >&2; exit 1 ;;
esac
STAGE=$(getent passwd "$DEPLOY_USER" | cut -d: -f6)/agenda-src
DEST=/opt/agenda

MIGRATIONS_APPLIED=0
case "${1:-}" in
  --migrations-applied) MIGRATIONS_APPLIED=1 ;;
  "") ;;
  *) echo "Usage: agenda-deploy [--migrations-applied]" >&2; exit 64 ;;
esac

[ -f "$STAGE/public/index.php" ] && [ -f "$STAGE/src/app.php" ] || { echo "No staged code in $STAGE" >&2; exit 1; }

# Copy the staged tree into a folder only root can write, so the deploy user can't change it
# while it's being checked and installed. The staging folder itself must be the real folder in
# the deploy user's home, not a link to somewhere else on the server.
WORK=$(mktemp -d /tmp/agenda-deploy.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
(cd "$STAGE" && [ "$(pwd -P)" = "$STAGE" ] && tar --exclude=./.git --exclude=./config.php --exclude=./data -cf - .) \
  | tar --no-same-owner --no-same-permissions -xf - -C "$WORK" || true
[ -f "$WORK/src/app.php" ] || { echo "Could not copy the staged code from $STAGE" >&2; exit 1; }
# Local configs hold keys; only the example, which holds every default, goes in.
find "$WORK" -maxdepth 1 -name 'config.*.php' ! -name config.example.php -exec rm -f {} +

# The repository has no links, special files or setuid files, so anything like that is refused.
ODD=$(find "$WORK" \( ! -type f ! -type d \) -o \( -type f -perm /6000 \))
if [ -n "$ODD" ]; then
  echo "Refusing to deploy: the staged code holds links, special files or setuid files:" >&2
  echo "$ODD" >&2
  exit 1
fi

# New database migrations are applied by hand, with the service stopped, before the new code goes in.
NEW_MIGRATIONS=""
for f in "$WORK"/deploy/migrations/*; do
  [ -e "$f" ] || continue
  b=$(basename "$f")
  [ -e "$DEST/deploy/migrations/$b" ] || NEW_MIGRATIONS="$NEW_MIGRATIONS $b"
done
if [ -n "$NEW_MIGRATIONS" ] && [ "$MIGRATIONS_APPLIED" -eq 0 ]; then
  echo "Not deployed: these migrations are new:$NEW_MIGRATIONS" >&2
  echo "Stop agenda-delivery.service, apply them as the README describes, then run the Deploy workflow by hand with 'migrations applied' ticked." >&2
  exit 2
fi

# Files outside /opt/agenda that only a person installs.
differs() { [ -f "$2" ] && ! cmp -s "$1" "$2"; }
PHPV=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')
differs "$WORK/deploy/systemd/agenda-delivery.service" /etc/systemd/system/agenda-delivery.service \
  && echo "Note: deploy/systemd/agenda-delivery.service differs from /etc/systemd/system/agenda-delivery.service; install it by hand."
if [ -f "/etc/php/$PHPV/fpm/pool.d/agenda.conf" ]; then
  sed "s#/etc/php/8.1/#/etc/php/$PHPV/#" "$WORK/deploy/php-fpm-pool.conf" | cmp -s - "/etc/php/$PHPV/fpm/pool.d/agenda.conf" \
    || echo "Note: deploy/php-fpm-pool.conf differs from the installed pool; install it by hand."
fi
[ -f "$DEST/whatsapp/package-lock.json" ] && ! cmp -s "$WORK/whatsapp/package-lock.json" "$DEST/whatsapp/package-lock.json" \
  && echo "Note: whatsapp/package-lock.json changed; run 'cd /opt/agenda/whatsapp && npm ci --omit=dev' by hand."
! cmp -s "$WORK/deploy/agenda-deploy.sh" "$0" \
  && echo "Note: deploy/agenda-deploy.sh differs from this script; install the new one by hand."

# Copied over the top, as install.sh does, so config.php, the venv and node_modules stay.
# Files removed from the repository stay on the server until removed by hand.
(cd "$WORK" && tar -cf - .) | tar --no-same-owner -xf - -C "$DEST"
chown -R root:root "$DEST" && chmod -R go-w "$DEST"
chown root:agenda "$DEST/config.php" && chmod 640 "$DEST/config.php"
sed "s#/usr/bin/php#$(readlink -f "$(command -v php)")#" "$DEST/deploy/adtool" > /usr/local/bin/adtool
chmod 755 /usr/local/bin/adtool

systemctl restart agenda-delivery.service
systemctl reload "php$PHPV-fpm"
systemctl is-active --quiet agenda-delivery.service || { echo "agenda-delivery.service is not running after the restart" >&2; exit 1; }
echo "Deployed $(date -u +%Y-%m-%dT%H:%M:%SZ)"
