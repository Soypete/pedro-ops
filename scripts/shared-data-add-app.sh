#!/bin/bash
set -euo pipefail

# Create the Secrets one app needs to use the shared Postgres and Redis.
#
# It writes Secrets only. It does not touch the database, Redis or any app, and
# it never prints a password. The role, the database and the Redis ACL line are
# in git; at the end the script says which of those are still missing.
#
# Usage:
#   ./scripts/shared-data-add-app.sh --app pedro --namespace chatbot --postgres --redis
#   ./scripts/shared-data-add-app.sh --app openwebui --namespace openwebui --redis
#   ./scripts/shared-data-add-app.sh --app exporter --redis      # no namespace: no URL Secret
#   DRY_RUN=1 ./scripts/shared-data-add-app.sh ...               # say what would change
#
# Secrets (created if missing, passwords never replaced, so it is safe to re-run):
#   openwebui/openwebui-db-<app>   Postgres role password (--postgres)
#   openwebui/shared-redis-auth    key <app>: Redis password (--redis)
#   <namespace>/<app>-shared-data  POSTGRES_URL and REDIS_URL, for the app to read
#
# See k8s/shared-data/README.md.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DATA_NS="openwebui"
PG_CLUSTER="openwebui-db"
PG_HOST="${PG_CLUSTER}-rw.${DATA_NS}.svc.cluster.local"
REDIS_HOST="shared-redis.${DATA_NS}.svc.cluster.local"
REDIS_SECRET="shared-redis-auth"
DRY_RUN="${DRY_RUN:-0}"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

ok()   { echo -e "  ${GREEN}✓${NC} $1"; }
warn() { echo -e "  ${YELLOW}!${NC} $1"; }
die()  { echo -e "${RED}✗ $1${NC}" >&2; exit 1; }
usage() { sed -n '4,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

APP="" APP_NS="" WANT_PG=0 WANT_REDIS=0
while [ $# -gt 0 ]; do
    case "$1" in
        --app)       APP="${2:-}"; shift 2 || die "--app needs a value" ;;
        --namespace) APP_NS="${2:-}"; shift 2 || die "--namespace needs a value" ;;
        --postgres)  WANT_PG=1; shift ;;
        --redis)     WANT_REDIS=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           die "unknown argument: $1 (try --help)" ;;
    esac
done

[[ "$APP" =~ ^[a-z][a-z0-9-]*$ ]] || die "--app must be lowercase letters, digits and dashes"
[ "$WANT_PG" = 1 ] || [ "$WANT_REDIS" = 1 ] || die "give --postgres, --redis or both"
if [ "$WANT_PG" = 1 ] && [ "$APP" = "openwebui" ]; then
    die "openwebui already has its database and login (Secret openwebui-secrets)"
fi

for bin in kubectl openssl base64; do
    command -v "$bin" >/dev/null || die "$bin not found in PATH"
done
kubectl get namespace "$DATA_NS" >/dev/null || die "cannot reach the cluster, or namespace ${DATA_NS} is missing"
if [ -n "$APP_NS" ]; then
    kubectl get namespace "$APP_NS" >/dev/null || die "namespace ${APP_NS} not found"
fi

b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

# Print one decoded key of a Secret; nothing if the Secret or key is absent.
# Any other failure stops the script: treating it as "absent" would replace a
# password that is in use.
read_key() {
    local ns="$1" name="$2" key="$3" encoded
    encoded="$(kubectl -n "$ns" get secret "$name" --ignore-not-found \
        -o go-template="{{with .data}}{{with index . \"$key\"}}{{.}}{{end}}{{end}}")" \
        || die "could not read Secret ${ns}/${name}"
    [ -z "$encoded" ] || printf '%s' "$encoded" | base64 -d
}

# Set keys on a Secret, creating it if needed and keeping its other keys.
# Usage: write_secret <namespace> <name> <type> <key> <value> [<key> <value>...]
# Values go through stdin, so they never appear in the process list.
write_secret() {
    local ns="$1" name="$2" type="$3" data="" keys="" exists
    shift 3
    while [ $# -gt 0 ]; do
        data+="${data:+,}\"$1\":\"$(b64 "$2")\""
        keys+="${keys:+, }$1"
        shift 2
    done
    if [ "$DRY_RUN" = 1 ]; then
        warn "[dry-run] would set ${ns}/${name}: ${keys}"
        return
    fi
    exists="$(kubectl -n "$ns" get secret "$name" --ignore-not-found -o name)" \
        || die "could not check Secret ${ns}/${name}"
    if [ -n "$exists" ]; then
        printf '{"data":{%s}}' "$data" \
            | kubectl -n "$ns" patch secret "$name" --type=merge --patch-file=/dev/stdin >/dev/null
    else
        printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"%s","namespace":"%s"},"type":"%s","data":{%s}}' \
            "$name" "$ns" "$type" "$data" | kubectl create -f - >/dev/null
    fi
    ok "${ns}/${name}: ${keys}"
}

echo "=== Shared data services: ${APP} ==="

URLS=()

if [ "$WANT_PG" = 1 ]; then
    PG_SECRET="${PG_CLUSTER}-${APP}"
    PG_PASSWORD="$(read_key "$DATA_NS" "$PG_SECRET" password)"
    if [ -n "$PG_PASSWORD" ]; then
        ok "${DATA_NS}/${PG_SECRET} exists, password kept"
    else
        PG_PASSWORD="$(openssl rand -hex 32)"
        write_secret "$DATA_NS" "$PG_SECRET" kubernetes.io/basic-auth username "$APP" password "$PG_PASSWORD"
        # CNPG then applies a changed password without waiting for a resync.
        [ "$DRY_RUN" = 1 ] || kubectl -n "$DATA_NS" label secret "$PG_SECRET" cnpg.io/reload=true >/dev/null
    fi
    # postgresql://, not postgres://: SQLAlchemy accepts only the long form.
    URLS+=(POSTGRES_URL "postgresql://${APP}:${PG_PASSWORD}@${PG_HOST}:5432/${APP}?sslmode=require")
fi

if [ "$WANT_REDIS" = 1 ]; then
    REDIS_PASSWORD="$(read_key "$DATA_NS" "$REDIS_SECRET" "$APP")"
    if [ -n "$REDIS_PASSWORD" ]; then
        ok "${DATA_NS}/${REDIS_SECRET} has a password for ${APP}, kept"
    else
        REDIS_PASSWORD="$(openssl rand -hex 32)"
        write_secret "$DATA_NS" "$REDIS_SECRET" Opaque "$APP" "$REDIS_PASSWORD"
    fi
    URLS+=(REDIS_URL "redis://${APP}:${REDIS_PASSWORD}@${REDIS_HOST}:6379/0")
fi

if [ -n "$APP_NS" ]; then
    write_secret "$APP_NS" "${APP}-shared-data" Opaque "${URLS[@]}"
fi

echo ""
echo "In git:"
in_git() {
    if grep -Eq "$2" "${REPO_ROOT}/$1"; then ok "$3 ($1)"; else warn "MISSING: $3, add it to $1"; fi
}
if [ "$WANT_PG" = 1 ]; then
    in_git k8s/openwebui/postgres.yaml "^ +- name: ${APP}\$" "role ${APP}"
    in_git k8s/shared-data/10-databases.yaml "^  owner: ${APP}\$" "database owned by ${APP}"
fi
if [ "$WANT_REDIS" = 1 ]; then
    in_git k8s/shared-data/20-redis-config.yaml "^ +user ${APP} " "Redis user ${APP}"
fi
