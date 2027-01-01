#!/bin/bash
set -euo pipefail

# Create (or update) an app user on the chatbot CNPG cluster (chatbot/pedro-db)
# and keep its password in OpenBAO. Defaults are for the Twitch bot (`pedro`
# on database `postgres`); override them for other apps, for example:
#
#   PEDRO_DB_NAME=pedro_agentware PEDRO_DB_USER=redditwatch \
#   PEDRO_DB_SCHEMAS="public redditwatch socialwatch" \
#   OPENBAO_PATH=apps/redditwatch-db ./scripts/pedro-db-create-app-user.sh
#
# WHY: pedro-twitch, pedro-keepalive and postgres-exporter-chatbot all log in
# as the `postgres` superuser, and that password was the literal word
# "password". The bots should have their own non-superuser login whose
# password lives in OpenBAO, so a rebuilt cluster can get it back.
#
# The bot runs its goose migrations at startup, which ALTER its tables, so
# the app user must OWN them, not just read and write them. This script moves
# the tables, views, sequences and functions in $DB_SCHEMAS of $DB_NAME from
# `postgres` to the app user, and hands it every schema except `public`. The superuser keeps full access, so nothing
# running today is affected.
#
# What it does NOT do: change pedro-secrets, restart any app, or change the
# `postgres` password. Switching the apps to `pedro` is a separate step,
# and restarting pedro-twitch needs a Twitch re-auth.
#
# Safe to rerun. It reuses the password already in OpenBAO unless ROTATE=1.
# It never prints the password.
#
# Usage:
#   ./scripts/pedro-db-create-app-user.sh             # create or update
#   DRY_RUN=1 ./scripts/pedro-db-create-app-user.sh   # show the plan only
#   ROTATE=1 ./scripts/pedro-db-create-app-user.sh    # new password
#
# Auth: uses $VAULT_TOKEN if set, otherwise the root token from $KEYS_FILE.

VAULT_ADDR="${VAULT_ADDR:-http://100.81.89.62:8200}"   # OpenBAO on blue1
KEYS_FILE="${OPENBAO_KEYS_FILE:-$HOME/.foundry/openbao-keys/pedro-ops-cluster/keys.json}"
MOUNT="${OPENBAO_MOUNT:-secret}"
SECRET_PATH="${OPENBAO_PATH:-apps/pedro-db}"
NAMESPACE="${PEDRO_DB_NAMESPACE:-chatbot}"
CLUSTER="${PEDRO_DB_CLUSTER:-pedro-db}"
DB_NAME="${PEDRO_DB_NAME:-postgres}"     # the bots' 12 tables live here, not in `pedro`
APP_USER="${PEDRO_DB_USER:-pedro}"
DB_SCHEMAS="${PEDRO_DB_SCHEMAS:-public}"  # space-separated
SCHEMA_ARRAY="ARRAY['$(echo "$DB_SCHEMAS" | sed "s/ \{1,\}/','/g")']"
DB_HOST="${PEDRO_DB_HOST:-postgres.${NAMESPACE}.svc.cluster.local}"
DB_PORT="${PEDRO_DB_PORT:-5432}"
DRY_RUN="${DRY_RUN:-0}"
ROTATE="${ROTATE:-0}"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

fail() { echo -e "${RED}$*${NC}" >&2; exit 1; }
ok()   { echo -e "      ${GREEN}✓ $*${NC}"; }
warn() { echo -e "      ${YELLOW}! $*${NC}"; }

echo "=== pedro-db app user ==="
echo "  Cluster:  ${NAMESPACE}/${CLUSTER}, database ${DB_NAME}"
echo "  User:     ${APP_USER}, schemas ${DB_SCHEMAS}"
echo "  OpenBAO:  ${VAULT_ADDR}  ${MOUNT}/${SECRET_PATH}"
echo ""

for bin in kubectl jq curl openssl; do
    command -v "$bin" >/dev/null || fail "missing $bin"
done

# --- cluster --------------------------------------------------------------
echo "[1/4] Find the primary"
kubectl get nodes >/dev/null 2>&1 || fail "Cannot reach the cluster: export KUBECONFIG=~/.foundry/kubeconfig"
POD="$(kubectl -n "$NAMESPACE" get pods \
    -l "cnpg.io/cluster=${CLUSTER},cnpg.io/instanceRole=primary" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
[ -n "$POD" ] || fail "No primary pod for ${NAMESPACE}/${CLUSTER}"
ok "primary is ${POD}"

psql_su() {   # psql as the superuser over the pod's local socket; SQL on stdin
    kubectl -n "$NAMESPACE" exec -i "$POD" -c postgres -- \
        psql -U postgres -d "$DB_NAME" -v ON_ERROR_STOP=1 -qtA "$@"
}

echo "[2/4] Objects to hand over in ${DB_NAME} (${DB_SCHEMAS})"
psql_su <<SQL
SELECT '      ' || CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'table'
       WHEN 'v' THEN 'view' WHEN 'm' THEN 'matview' WHEN 'S' THEN 'sequence' END
       || ' ' || n.nspname || '.' || c.relname || ' (owner ' || pg_get_userbyid(c.relowner) || ')'
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = ANY(${SCHEMA_ARRAY}) AND c.relkind IN ('r','p','v','m','S')
  AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype = 'e')
ORDER BY 1;
SQL

if [ "$DRY_RUN" = "1" ]; then
    warn "DRY_RUN=1: stopping before any change"
    exit 0
fi

# --- password in OpenBAO --------------------------------------------------
echo "[3/4] Password in OpenBAO"
if [ -z "${VAULT_TOKEN:-}" ]; then
    [ -f "$KEYS_FILE" ] || fail "No \$VAULT_TOKEN and no keys file at ${KEYS_FILE}"
    VAULT_TOKEN="$(jq -r .root_token "$KEYS_FILE")"
    warn "using the root token from ${KEYS_FILE}"
fi
bao_curl() {   # the token goes to curl through a file descriptor, not its argv
    curl -sS -m 15 -H @<(printf 'X-Vault-Token: %s\n' "$VAULT_TOKEN") \
        -H 'Content-Type: application/json' "$@" \
        "${VAULT_ADDR}/v1/${MOUNT}/data/${SECRET_PATH}"
}
bao_get() { bao_curl -X GET; }
bao_put() { bao_curl -X POST --data-binary @-; }   # JSON body on stdin
[ "$(curl -s -m 10 -o /dev/null -w '%{http_code}' "${VAULT_ADDR}/v1/sys/health" || echo 000)" = "200" ] \
    || fail "OpenBAO not healthy at ${VAULT_ADDR}"

PASSWORD=""
if [ "$ROTATE" != "1" ]; then
    PASSWORD="$(bao_get | jq -r '.data.data.password // empty' 2>/dev/null || true)"
fi
if [ -z "$PASSWORD" ]; then
    # 40 URL-safe characters, so the password needs no escaping in a URL
    PASSWORD="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | cut -c1-40)"
    [ "${#PASSWORD}" -eq 40 ] || fail "password generation failed"
    # Written BEFORE Postgres is changed: if the next step fails, a rerun
    # reuses this password instead of losing it.
    jq -n --arg u "$APP_USER" --arg p "$PASSWORD" --arg h "$DB_HOST" \
          --arg port "$DB_PORT" --arg d "$DB_NAME" \
          '{data: {username: $u, password: $p, host: $h, port: $port, database: $d,
                   url: "postgres://\($u):\($p)@\($h):\($port)/\($d)?sslmode=require"}}' \
        | bao_put | jq -e '.data.version' >/dev/null \
        || fail "OpenBAO write failed"
    ok "new password stored at ${MOUNT}/${SECRET_PATH}"
else
    ok "reusing the password already at ${MOUNT}/${SECRET_PATH}"
fi

# --- role, grants, ownership ----------------------------------------------
echo "[4/4] Role, grants and ownership"
# The password reaches psql on stdin as a variable, never in argv, and
# statement logging is off for this session so it stays out of the logs.
{
    printf '\\set pw %s\n' "$PASSWORD"
    cat <<SQL
SET log_statement = 'none';
SET log_min_duration_statement = -1;
SELECT format('CREATE ROLE %I LOGIN', '${APP_USER}')
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${APP_USER}') \gexec
ALTER ROLE "${APP_USER}" LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'pw';
GRANT CONNECT ON DATABASE "${DB_NAME}" TO "${APP_USER}";
DO \$\$
DECLARE r record;
BEGIN
  FOR r IN SELECT nspname FROM pg_namespace WHERE nspname = ANY(${SCHEMA_ARRAY}) LOOP
    IF r.nspname = 'public' THEN
      EXECUTE format('GRANT USAGE, CREATE ON SCHEMA public TO %I', '${APP_USER}');
    ELSE
      EXECUTE format('ALTER SCHEMA %I OWNER TO %I', r.nspname, '${APP_USER}');
    END IF;
  END LOOP;
  -- Tables first: owned sequences (serial/identity) follow their table.
  FOR r IN
    SELECT c.oid::regclass AS obj, c.relkind
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = ANY(${SCHEMA_ARRAY}) AND c.relkind IN ('r','p','v','m','S')
      AND pg_get_userbyid(c.relowner) = 'postgres'
      AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype = 'e')
    ORDER BY (c.relkind = 'S')
  LOOP
    -- A sequence owned by a table column already moved with its table.
    IF pg_get_userbyid((SELECT relowner FROM pg_class WHERE oid = r.obj)) = 'postgres' THEN
      EXECUTE format('ALTER %s %s OWNER TO %I',
        CASE r.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW'
                       WHEN 'S' THEN 'SEQUENCE' ELSE 'TABLE' END,
        r.obj, '${APP_USER}');
    END IF;
  END LOOP;
  FOR r IN
    SELECT p.oid::regprocedure AS obj, p.prokind
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = ANY(${SCHEMA_ARRAY}) AND pg_get_userbyid(p.proowner) = 'postgres'
      AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
  LOOP
    EXECUTE format('ALTER %s %s OWNER TO %I',
      CASE r.prokind WHEN 'p' THEN 'PROCEDURE' ELSE 'FUNCTION' END, r.obj, '${APP_USER}');
  END LOOP;
END
\$\$;
SQL
} | psql_su
ok "role ${APP_USER} owns the objects in ${DB_NAME} (${DB_SCHEMAS})"

# Log in as the new user over TCP, as the apps will. The password goes in on
# stdin; PGPASSWORD exists only inside the pod's shell.
RESULT="$(printf '%s\n' "$PASSWORD" | kubectl -n "$NAMESPACE" exec -i "$POD" -c postgres -- \
    sh -c 'read -r PGPASSWORD; export PGPASSWORD; psql -h 127.0.0.1 -U "$1" -d "$2" -tA -c "SELECT current_user, NOT rolsuper FROM pg_roles WHERE rolname = current_user"' \
    _ "$APP_USER" "$DB_NAME" 2>&1 || true)"
unset PASSWORD
[ "$RESULT" = "${APP_USER}|t" ] || fail "login check as ${APP_USER} failed: ${RESULT}"
ok "${APP_USER} can log in and is not a superuser"

echo ""
echo -e "${GREEN}Done.${NC} Next: point the app's database URL at the url field of"
echo "  ${MOUNT}/${SECRET_PATH}, then restart the app."
