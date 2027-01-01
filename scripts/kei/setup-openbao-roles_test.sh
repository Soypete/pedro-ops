#!/usr/bin/env bash
# Tests setup-openbao-roles.sh against a fake bao. Contacts no server.
#   scripts/kei/setup-openbao-roles_test.sh
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/setup-openbao-roles.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"

# Keeps policies and roles as files in $FAKE_STATE, logs each call, and fails
# on any command the script has no business running.
cat >"$tmp/bin/bao" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$FAKE_STATE/calls"
echo "${0##*/}" >>"$FAKE_STATE/cli"
case "${FAKE_MODE:-}" in
denied) printf 'Error making API request.\n\nCode: 403. Errors:\n\n* permission denied\n' >&2; exit 2 ;;
unreachable) echo 'dial tcp 127.0.0.1:1: connect: connection refused' >&2; exit 2 ;;
write-denied) case "$1 $2" in write*|"policy write") echo 'Code: 403. permission denied' >&2; exit 2 ;; esac ;;
esac
file() { echo "$FAKE_STATE/$(tr / _ <<<"$1")"; }
case "$1 $2" in
"policy read") cat "$(file "$3")" 2>/dev/null || { echo "No policy named: $3" >&2; exit 2; } ;;
"policy write") [ "$4" = - ]; cat >"$(file "$3")" ;;
"read -format=json") cat "$(file "$3")" 2>/dev/null || { echo "No value found at $3" >&2; exit 2; } ;;
"write auth/"*)
	path=$2; shift 2
	printf '%s\n' "$@" | jq -Rn '{data: ([inputs | capture("^(?<key>[^=]+)=(?<value>.*)$")
		| if .key | test("names$|namespaces$|policies$") then .value |= split(",")
		  elif .key | test("ttl$|period$|uses$") then .value |= tonumber else . end] | from_entries)}' >"$(file "$path")" ;;
*) echo "fake bao: unexpected command: $*" >&2; exit 99 ;;
esac
EOF
chmod +x "$tmp/bin/bao"
export PATH="$tmp/bin:$PATH" BAO_ADDR=http://fake.invalid BAO_TOKEN=test-token-do-not-print
unset VAULT_ADDR VAULT_TOKEN FAKE_MODE

count=0 failures=0
new() { count=$((count + 1)); FAKE_STATE="$tmp/state$count"; export FAKE_STATE; mkdir "$FAKE_STATE"; : >"$FAKE_STATE/calls"; }
run() { code=0; out=$("$script" "$@" 2>&1) || code=$?; }
ok() { # description, command...
	local what=$1; shift
	if "$@"; then echo "ok   $what"; else echo "FAIL $what"; printf '%s\n' "$out" | sed 's/^/     /'; failures=$((failures + 1)); fi
}
code_is() { [ "$code" -eq "$1" ]; }
says() { grep -qF -- "$1" <<<"$out"; }
silent_on() { ! says "$1"; }
writes() { [ "$(grep -cE '^(policy )?write ' "$FAKE_STATE/calls")" -eq "$1" ]; }
calls() { [ "$(wc -l <"$FAKE_STATE/calls")" -eq "$1" ]; }
role=auth_kubernetes_role_pedro-bots-monitor
used_only() { [ "$(sort -u "$FAKE_STATE/cli")" = "$1" ]; }
field() { [ "$(jq -c ".data.$1" "$FAKE_STATE/$role")" = "$2" ]; }
unchanged() { cmp -s "$FAKE_STATE/$1" "$tmp/before"; }

new; BAO_ADDR='' run
ok "offline preview succeeds" code_is 0
ok "offline preview never calls bao" calls 0
ok "offline preview prints a policy" says 'path "secret/data/apps/kei/pedro-bots-cfp" {'
ok "offline preview prints a role" says 'bound_service_account_names=pedro-bots-social'
ok "no role for research" silent_on research
ok "app secrets are off by default" silent_on apps/discord
BAO_ADDR='' run --apply
ok "apply needs BAO_ADDR" code_is 1

new; run
ok "preview on an empty server succeeds" code_is 0
ok "preview writes nothing" writes 0
ok "preview says missing" says "missing: role auth/kubernetes/role/pedro-bots-monitor"
run --check
ok "check fails when missing" code_is 1
run --apply
ok "create succeeds" code_is 0
ok "create writes 5 policies and 5 roles" writes 10
ok "role is bound to one service account" field bound_service_account_names '["pedro-bots-monitor"]'
ok "role is bound to one namespace" field bound_service_account_namespaces '["redditwatch"]'
ok "role has one policy" field token_policies '["pedro-bots-monitor"]'
ok "token lives 10 minutes" field token_max_ttl 600
ok "policy has one path" test "$(grep -c '^path' "$FAKE_STATE/pedro-bots-monitor")" -eq 1
ok "the token is never printed" silent_on test-token
role=auth_kubernetes_role_pedro-twitch
ok "pedro-twitch: bound to its service account" field bound_service_account_names '["pedro-twitch"]'
ok "pedro-twitch: bound to chatbot" field bound_service_account_namespaces '["chatbot"]'
ok "pedro-twitch: role has one policy" field token_policies '["pedro-twitch"]'
ok "pedro-twitch: reads only its own token" test "$(grep '^path' "$FAKE_STATE/pedro-twitch")" = 'path "secret/data/apps/kei/pedro-twitch" {'
role=auth_kubernetes_role_pedro-bots-monitor
run --check
ok "check passes after create" code_is 0
: >"$FAKE_STATE/calls"; run --apply
ok "already correct: succeeds" code_is 0
ok "already correct: writes nothing" writes 0
ok "already correct: says so" says "Nothing is missing."

jq '.data.bound_service_account_names = ["*"]' "$FAKE_STATE/$role" >"$tmp/before"
cp "$tmp/before" "$FAKE_STATE/$role"
rm "$FAKE_STATE/pedro-bots-cfp"
run
ok "differs: preview shows the diff" says "-bound_service_account_names=*"
run --check
ok "differs: check fails" code_is 1
: >"$FAKE_STATE/calls"; run --apply
ok "differs: apply refuses" code_is 1
ok "differs: nothing written, not even what is missing" writes 0
ok "differs: role is unchanged" unchanged "$role"
run --apply --update
ok "differs: update succeeds" code_is 0
ok "differs: update writes only those two" writes 2
ok "differs: update fixes the role" field bound_service_account_names '["pedro-bots-monitor"]'

echo 'path "secret/*" { capabilities = ["read"] }' >"$FAKE_STATE/pedro-bots-social"
run --apply
ok "a wider policy is a difference" says '-path "secret/*"'
run --apply --update
jq '.data.token_period = 3600' "$FAKE_STATE/$role" >"$tmp/before"; cp "$tmp/before" "$FAKE_STATE/$role"
run --check
ok "a renewable-forever token is a difference" says "-token_period=3600"

new; run --apply --with-app-secrets
ok "app secrets: 9 policies and 5 roles" writes 14
ok "app secrets: role has both policies" field token_policies '["pedro-bots-monitor","pedro-bots-monitor-apps"]'
ok "app secrets: pedro-twitch gets none" test ! -e "$FAKE_STATE/pedro-twitch-apps"
role=auth_kubernetes_role_pedro-twitch
ok "app secrets: pedro-twitch role is unchanged" field token_policies '["pedro-twitch"]'
role=auth_kubernetes_role_pedro-bots-monitor
ok "app secrets: three paths" test "$(grep -c '^path' "$FAKE_STATE/pedro-bots-monitor-apps")" -eq 3
run --check --with-app-secrets
ok "app secrets: check passes" code_is 0
run --check
ok "app secrets: check without the flag reports them" code_is 1

for mode in denied unreachable; do
	export FAKE_MODE=$mode
	new; run
	ok "$mode: preview fails" code_is 1
	ok "$mode: preview still prints the last role" says "unknown: role auth/kubernetes/role/pedro-twitch"
	ok "$mode: nothing is called missing" silent_on "missing: "
	ok "$mode: preview stops asking" calls 1
	new; run --apply --update
	ok "$mode: apply fails" code_is 1
	ok "$mode: apply writes nothing" writes 0
	run --check
	ok "$mode: check fails" code_is 1
done
export FAKE_MODE=write-denied
new; run --apply
ok "write denied: fails" code_is 1
ok "write denied: stops at the first" writes 1
ok "write denied: names it" says "failed: policy pedro-bots-monitor"
unset FAKE_MODE

new; run --apply --namespace other --auth-mount k8s/home --kv-mount kv
role=auth_k8s_home_role_pedro-bots-monitor
ok "flags: namespace" field bound_service_account_namespaces '["other"]'
role=auth_k8s_home_role_pedro-twitch
ok "flags: pedro-twitch stays in chatbot" field bound_service_account_namespaces '["chatbot"]'
ok "flags: kv mount" grep -qF '"kv/data/apps/kei/pedro-bots-monitor"' "$FAKE_STATE/pedro-bots-monitor"

# A PATH with only the tools the script needs, so a real bao or vault on this
# machine cannot be found.
mkdir "$tmp/tools" "$tmp/vault"
for tool in bash cat diff env grep jq mktemp rm tr; do ln -s "$(command -v "$tool")" "$tmp/tools/$tool"; done
cp "$tmp/bin/bao" "$tmp/vault/vault"

new; PATH="$tmp/vault:$tmp/tools" VAULT_ADDR=http://fake.invalid run --apply
ok "only vault: apply succeeds" code_is 0
ok "only vault: says so" says "Using the vault CLI."
PATH="$tmp/vault:$tmp/tools" VAULT_ADDR=http://fake.invalid run --check
ok "only vault: check passes" code_is 0
ok "only vault: vault ran" used_only vault
new; PATH="$tmp/vault:$tmp/tools" run
ok "only vault with only BAO_ADDR: fails" code_is 1
ok "only vault with only BAO_ADDR: asks for VAULT_ADDR" says "set VAULT_ADDR"
ok "only vault with only BAO_ADDR: contacts nothing" calls 0

new; PATH="$tmp/vault:$tmp/bin:$tmp/tools" VAULT_ADDR=http://fake.invalid run
ok "both: preview succeeds" code_is 0
ok "both: says bao" says "Using the bao CLI."
ok "both: only bao ran" used_only bao

new; PATH="$tmp/tools" run
ok "neither: fails" code_is 1
ok "neither: names both" says "neither bao nor vault is installed"
PATH="$tmp/tools" BAO_ADDR='' run
ok "neither: offline preview still works" code_is 0

new
for args in "--namespace *" "--namespace a,b" "--auth-mount +" "--kv-mount secret/*" "--kv-mount /secret" "--namespace" \
	"--update" "--check --update" "--apply --check" "hvs.pasted"; do
	set -f
	# shellcheck disable=SC2086 # split on purpose
	run $args
	set +f
	ok "rejected: $args" code_is 2
done
ok "an unknown argument is not echoed" silent_on hvs.pasted
ok "rejected arguments never reach bao" calls 0

echo
if [ "$failures" -gt 0 ]; then echo "$failures failed"; exit 1; fi
echo "All passed."
