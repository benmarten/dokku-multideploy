#!/usr/bin/env bash
# Regression tests for state that a backup plus config must carry to a new server.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/dokku-multideploy-migration.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

RED='' GREEN='' YELLOW='' BLUE='' NC=''
DRY_RUN=false
SSH_ALIAS=test-host
SSH_LOG="$TMP_ROOT/ssh.log"
SSH_STDIN="$TMP_ROOT/ssh.stdin"

# Records every ssh call's arguments, and its stdin when one is piped in.
ssh() {
    printf '%s\n' "$*" >> "$SSH_LOG"
    if [ ! -t 0 ] && [ "${1:-}" != "-n" ]; then cat >> "$SSH_STDIN"; fi
    case "$*" in
        *"plugin:list"*) echo "nginx-cors 0.1.0 enabled" ;;
        *"test -f /home/dokku/"*"/NGINX_CORS"*) echo "yes" ;;
    esac
    return 0
}

# shellcheck source=/dev/null
. "$REPO_ROOT/lib/deploy_ops.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/lib/backup_restore.sh"

fail() { echo "FAIL: $1" >&2; exit 1; }
reset_ssh() { : > "$SSH_LOG"; : > "$SSH_STDIN"; }

# --- nginx CORS: a missing key leaves the server alone -----------------------
reset_ssh
apply_nginx_cors_configuration '{"domain":"app.example.com"}' app-example-com
[ ! -s "$SSH_LOG" ] || fail "missing nginx_cors must not touch the server, got: $(cat "$SSH_LOG")"

reset_ssh
apply_nginx_cors_configuration '{"domain":"app.example.com","nginx_cors":false}' app-example-com
grep -q "nginx-cors:disable app-example-com" "$SSH_LOG" || fail "nginx_cors=false must still disable CORS"

reset_ssh
apply_nginx_cors_configuration '{"domain":"app.example.com","nginx_cors_origin":"https://viewer.example"}' app-example-com
grep -q "nginx-cors:set-origin" "$SSH_LOG" || fail "nginx_cors_origin must still set the origin"

# --- MySQL service password: saved privately, applied via stdin only ----------
BACKUP_DIR="$TMP_ROOT/backup"; mkdir -p "$BACKUP_DIR"
SECRET="p'w\\d-$(date +%s)"
record_mysql_service_password "$BACKUP_DIR" mysql-app "$SECRET"
record_mysql_service_password "$BACKUP_DIR" mysql-other "other"
[ "$(backed_up_mysql_service_password "$BACKUP_DIR" mysql-app)" = "$SECRET" ] || fail "saved password must round-trip"
[ "$(backed_up_mysql_service_password "$BACKUP_DIR" mysql-other)" = "other" ] || fail "second service must not overwrite the first"
[ -z "$(backed_up_mysql_service_password "$BACKUP_DIR" mysql-missing)" ] || fail "unknown service must have no password"
mode=$(stat -f '%Lp' "$BACKUP_DIR/mysql-passwords.json" 2>/dev/null || stat -c '%a' "$BACKUP_DIR/mysql-passwords.json")
[ "$mode" = "600" ] || fail "mysql-passwords.json must be mode 600, got $mode"

reset_ssh
apply_mysql_service_password mysql-app "$SECRET"
if grep -qF -- "$SECRET" "$SSH_LOG"; then fail "password must not appear in ssh arguments"; fi
grep -q "ALTER USER 'mysql'@'%%'" "$SSH_STDIN" || fail "remote script must set the service user's password"
encoded=$(printf '%s' "$SECRET" | base64 | tr -d '\n')
grep -qF -- "$encoded" "$SSH_STDIN" || fail "password must be sent base64-encoded on stdin"

echo "migration_state: all tests passed"
