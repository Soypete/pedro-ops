#!/usr/bin/env bash
# Give each pedro-bots CronJob and the Twitch bot (pedro-twitch) an OpenBao role
# that can read only its own Kei token. Safe to rerun: it adds what is missing,
# never deletes, and leaves anything that differs alone unless --update is given.
#
#   scripts/kei/setup-openbao-roles.sh            # preview; offline if no address is set
#   export BAO_ADDR=https://HOST:8200             # then sign in: bao login
#                                                 # (with vault: VAULT_ADDR, vault login)
#   scripts/kei/setup-openbao-roles.sh            # preview, compared with the server
#   scripts/kei/setup-openbao-roles.sh --apply    # create what is missing
#   scripts/kei/setup-openbao-roles.sh --check    # read back, report differences
#
# Uses bao when it is installed, otherwise vault. The token comes from that
# CLI's own environment (BAO_TOKEN, VAULT_TOKEN or a login).
# This script never takes, reads or prints a token, and never reads a secret.
#
# Role, policy, service account and Kei principal share one name. The jobs
# (pedro-bots-<job>) follow pedro-bots charts/pedro-agents at 418e4d3,
# templates/_helpers.tpl and kei-accounts.yaml. pedro-twitch is the service
# account in iam_pedro charts/pedro-bots, release pedro, namespace chatbot.
# Research has no role: its chart has no CronJob or service account for it. It
# runs by hand. Its token is at secret/apps/kei/pedro-bots-research, key
# kei_runtime_token.
set -euo pipefail

PRINCIPALS=(pedro-bots-monitor pedro-bots-suggest pedro-bots-social pedro-bots-cfp pedro-twitch)
TWITCH_NAMESPACE=chatbot

# principal|app secrets the pedro-agents chart injects when vault.enabled is on.
# It gives every job all three, and a pod does not start if it may not read one
# of them. A principal without a row (pedro-twitch) gets none.
# Only used with --with-app-secrets.
APP_SECRETS=(
	"pedro-bots-monitor|apps/redditwatch apps/discord apps/supabase"
	"pedro-bots-suggest|apps/redditwatch apps/discord apps/supabase"
	"pedro-bots-social|apps/redditwatch apps/discord apps/supabase"
	"pedro-bots-cfp|apps/redditwatch apps/discord apps/supabase"
)

# 10 minutes. The injector runs as an init container only
# (agent-pre-populate-only), so the token is used once, seconds after login.
# The rest is room for retries. A job's run time does not matter.
TOKEN_TTL=600

usage() {
	cat <<EOF
usage: $0 [--apply [--update] | --check] [options]
  (no mode)            preview: print what would be written, write nothing
  --apply              create missing policies and roles
  --update             with --apply: also overwrite the ones that differ
  --check              read everything back; exit 1 if anything is missing or differs
  --with-app-secrets   also allow the app secrets the jobs need with vault.enabled=true
  --namespace NAME     namespace of the pedro-bots jobs (default redditwatch);
                       pedro-twitch is always in $TWITCH_NAMESPACE
  --auth-mount PATH    Kubernetes auth mount (default kubernetes)
  --kv-mount PATH      KV v2 mount (default secret; the charts hardcode it for Kei tokens)
EOF
}
die() { echo "$*" >&2; exit 1; }
bad_usage() { echo "$*" >&2; usage >&2; exit 2; }

mode=preview update=false app_secrets=false
namespace=redditwatch auth_mount=kubernetes kv_mount=secret
set_mode() { [ "$mode" = preview ] || bad_usage "use only one of --apply and --check"; mode=$1; }
while [ $# -gt 0 ]; do
	case "$1" in
	--apply) set_mode apply ;;
	--check) set_mode check ;;
	--update) update=true ;;
	--with-app-secrets) app_secrets=true ;;
	--namespace | --auth-mount | --kv-mount)
		[ $# -ge 2 ] || bad_usage "$1 needs a value"
		case "$1" in
		--namespace) namespace=$2 ;;
		--auth-mount) auth_mount=$2 ;;
		--kv-mount) kv_mount=$2 ;;
		esac
		shift ;;
	-h | --help) usage; exit 0 ;;
	*) bad_usage "unknown argument" ;; # not echoed: it could be a pasted token
	esac
	shift
done
if $update && [ "$mode" != apply ]; then bad_usage "--update needs --apply"; fi

# Plain names only, so a wildcard can never reach a role or a policy path.
LC_ALL=C
[[ $namespace =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || bad_usage "--namespace must be a plain Kubernetes name"
for mount in "$auth_mount" "$kv_mount"; do
	[[ $mount =~ ^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$ ]] || bad_usage "mounts must be plain paths without wildcards or outer slashes"
done

app_paths() { # principal; prints nothing when it has no app secrets
	local row
	for row in "${APP_SECRETS[@]}"; do
		if [ "${row%%|*}" = "$1" ]; then echo "${row#*|}"; fi
	done
}
gets_app_policy() { $app_secrets && [ -n "$(app_paths "$1")" ]; }

namespace_of() { # principal
	case "$1" in
	pedro-twitch) echo "$TWITCH_NAMESPACE" ;;
	*) echo "$namespace" ;;
	esac
}

# Every object is "kind|principal". Policies come before the role that names them.
objects=()
for principal in "${PRINCIPALS[@]}"; do
	objects+=("policy|$principal")
	if gets_app_policy "$principal"; then objects+=("app-policy|$principal"); fi
	objects+=("role|$principal")
done

name_of() { # kind principal
	case "$1" in
	policy) echo "$2" ;;
	app-policy) echo "$2-apps" ;;
	role) echo "auth/$auth_mount/role/$2" ;;
	esac
}

allow_read() { printf 'path "%s/data/%s" {\n  capabilities = ["read"]\n}\n' "$kv_mount" "$1"; }

wanted() { # kind principal
	local path policies
	case "$1" in
	policy) allow_read "apps/kei/$2" ;;
	app-policy)
		for path in $(app_paths "$2"); do allow_read "$path"; done ;;
	role)
		policies=$2
		if gets_app_policy "$2"; then policies+=",$2-apps"; fi
		# The empty and zero fields are ones that could widen access or
		# lengthen the token, so a role that sets them counts as different.
		cat <<EOF
bound_service_account_names=$2
bound_service_account_namespaces=$(namespace_of "$2")
bound_service_account_namespace_selector=
audience=
token_policies=$policies
token_ttl=$TOKEN_TTL
token_max_ttl=$TOKEN_TTL
token_explicit_max_ttl=0
token_period=0
token_num_uses=0
EOF
		;;
	esac
}

# A role as the server returns it, in the format of wanted().
role_lines() {
	jq -r '.data as $d
		| def list($k): ($d[$k] // []) | sort | join(",");
		def text($k): $d[$k] // "";
		def number($k): $d[$k] // 0;
		"bound_service_account_names=\(list("bound_service_account_names"))",
		"bound_service_account_namespaces=\(list("bound_service_account_namespaces"))",
		"bound_service_account_namespace_selector=\(text("bound_service_account_namespace_selector"))",
		"audience=\(text("audience"))",
		"token_policies=\(list("token_policies"))",
		"token_ttl=\(number("token_ttl"))",
		"token_max_ttl=\(number("token_max_ttl"))",
		"token_explicit_max_ttl=\(number("token_explicit_max_ttl"))",
		"token_period=\(number("token_period"))",
		"token_num_uses=\(number("token_num_uses"))"'
}

errors=$(mktemp)
trap 'rm -f "$errors"' EXIT

# Sets state (found, missing or error) and, when found, have. Only the CLI's
# own "not there" messages count as missing: a denied or failed read must not
# look like something to create.
fetch() { # kind principal
	local name; name=$(name_of "$1" "$2")
	state=found
	if [ "$1" = role ]; then
		have=$("$cli" read -format=json "$name" 2>"$errors") || state=error
		if [ "$state" = found ]; then have=$(role_lines <<<"$have" 2>"$errors") || state=error; fi
	else
		have=$("$cli" policy read "$name" 2>"$errors") || state=error
	fi
	if [ "$state" = error ] && grep -qE 'No value found at|No policy named' "$errors"; then state=missing; fi
}

write_object() { # kind principal
	local name line fields=()
	name=$(name_of "$1" "$2")
	if [ "$1" = role ]; then
		while IFS= read -r line; do fields+=("$line"); done < <(wanted "$1" "$2")
		"$cli" write "$name" "${fields[@]}" >/dev/null
	else
		wanted "$1" "$2" | "$cli" policy write "$name" - >/dev/null
	fi
}

online=true
if [ -z "${BAO_ADDR:-}${VAULT_ADDR:-}" ]; then
	[ "$mode" = preview ] || die "set BAO_ADDR or VAULT_ADDR first: --$mode needs the server"
	online=false
	echo "BAO_ADDR and VAULT_ADDR are not set: not compared with a server."
else
	if command -v bao >/dev/null; then
		cli=bao
	elif command -v vault >/dev/null; then
		cli=vault
		# vault ignores BAO_ADDR and would fall back to localhost.
		[ -n "${VAULT_ADDR:-}" ] || die "bao is not installed, and vault does not read BAO_ADDR: set VAULT_ADDR"
	else
		die "neither bao nor vault is installed"
	fi
	command -v jq >/dev/null || die "jq is not installed"
	echo "Using the $cli CLI."
fi

# First look at everything, then write, so a problem stops the run before the
# first write.
failed=false differs=0 to_write=()
for object in "${objects[@]}"; do
	kind=${object%%|*} principal=${object#*|}
	want=$(wanted "$kind" "$principal")
	label="${kind/app-/} $(name_of "$kind" "$principal")"
	state=unknown have=
	if $online; then fetch "$kind" "$principal"; fi
	if [ "$state" = error ]; then
		echo "cannot read $label:" >&2
		cat "$errors" >&2
		[ "$mode" = preview ] || die "Stopped. Nothing was written."
		echo "The rest of the preview is not compared with the server." >&2
		failed=true online=false state=unknown
	fi
	if [ "$state" = found ]; then
		if [ "$have" = "$want" ]; then echo "ok: $label"; continue; fi
		state=differs
		differs=$((differs + 1))
	fi
	to_write+=("$object")
	echo
	echo "$state: $label"
	if [ "$state" = differs ]; then
		# diff exits 1 when the inputs differ, which is why we are here.
		diff -U 99 -L server -L wanted <(printf '%s\n' "$have") <(printf '%s\n' "$want") || true
	elif [ "$mode" != check ]; then
		printf '%s\n' "$want"
	fi
done
echo

if $failed; then die "Preview only: the server could not be read."; fi
if [ ${#to_write[@]} -eq 0 ]; then echo "Nothing is missing."; exit 0; fi

case "$mode" in
preview) echo "Preview only, nothing was written. --apply creates what is missing; what differs also needs --update." ;;
check) die "${#to_write[@]} missing or different." ;;
apply)
	if [ "$differs" -gt 0 ] && ! $update; then
		die "$differs already exist and differ. Nothing was written. Review the diff, then add --update to overwrite."
	fi
	for object in "${to_write[@]}"; do
		kind=${object%%|*} principal=${object#*|}
		label="${kind/app-/} $(name_of "$kind" "$principal")"
		write_object "$kind" "$principal" || die "failed: $label. Stopped; rerun to continue."
		echo "written: $label"
	done
	echo "Done. Verify with --check and the same options." ;;
esac
