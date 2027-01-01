# Kei scripts

## setup-model-profiles.sh

Gives each Pedro agent workspace in Kei its model profile: the profile itself,
the workspace default, and an assignment to every agent in the workspace. The
table at the top of the script lists the workspaces and the model each agent
runs today.

It only adds what is missing. It never edits or deletes, and a profile with a
different model than the table is reported, not changed.

```bash
kei login                                        # needs an org admin
export KEI_PEDROGPT_URL=https://HOST/v1          # pedrogpt's OpenAI-compatible URL
scripts/kei/setup-model-profiles.sh              # preview: prints what is missing
scripts/kei/setup-model-profiles.sh --run        # create it
```

The preview ends with `Nothing is missing.` when everything exists. It needs
`kei` and `jq`.

`KEI_PEDROGPT_URL` is not committed because this repo is public. The script
reads it only when it has to create a profile.

## setup-openbao-roles.sh

Gives each pedro-bots CronJob and the Twitch bot an OpenBao role that can read
only its own Kei token. Role, policy, service account and Kei principal share one
name. The job names and paths come from the pedro-bots chart
(`charts/pedro-agents` at `418e4d3`). `pedro-twitch` comes from the iam_pedro
chart (`charts/pedro-bots`, release `pedro`). Nothing uses its role until that
chart runs kei-proxy.

| Runs as | Namespace | Role, policy and service account | The policy may read |
|---|---|---|---|
| monitor job | `redditwatch` | `pedro-bots-monitor` | `secret/data/apps/kei/pedro-bots-monitor` |
| suggest job | `redditwatch` | `pedro-bots-suggest` | `secret/data/apps/kei/pedro-bots-suggest` |
| social job | `redditwatch` | `pedro-bots-social` | `secret/data/apps/kei/pedro-bots-social` |
| cfp job | `redditwatch` | `pedro-bots-cfp` | `secret/data/apps/kei/pedro-bots-cfp` |
| Twitch bot | `chatbot` | `pedro-twitch` | `secret/data/apps/kei/pedro-twitch` |

Each role is bound to that one service account in that one namespace.
Research has no role: the chart has no CronJob or service account for it, and it
runs by hand. Its token is in OpenBao at `secret/apps/kei/pedro-bots-research`,
key `kei_runtime_token`.

Login tokens live 10 minutes and cannot be renewed past that. The injector runs
only as an init container, so it uses the token once, seconds after login.
OpenBao also adds its built-in `default` policy to every token.

### Preview, apply, check

It needs `jq` and either the `bao` or the `vault` CLI. It uses `bao` when both
are installed, and prints which one it uses. With `vault`, set `VAULT_ADDR`
instead of `BAO_ADDR` and sign in with `vault login`.

The token must be allowed to read and write policies and
`auth/kubernetes/role/*`. It comes from the CLI's own environment. The script
never takes it as an argument and never reads a secret.

```bash
scripts/kei/setup-openbao-roles.sh            # no address set: prints everything, contacts nothing
export BAO_ADDR=https://HOST:8200             # then sign in: bao login
scripts/kei/setup-openbao-roles.sh            # preview, compared with the server
scripts/kei/setup-openbao-roles.sh --apply    # create what is missing
scripts/kei/setup-openbao-roles.sh --check    # read back; exits 1 on any difference
```

If something exists and differs, `--apply` shows the diff and writes nothing at
all. Add `--update` to overwrite it.

`--namespace`, `--auth-mount` and `--kv-mount` change the defaults
(`redditwatch`, `kubernetes`, `secret`). `--namespace` moves only the jobs;
`pedro-twitch` stays in `chatbot`. Both charts hardcode `secret` for the Kei
tokens, so another KV mount also needs a change in both.

Roles set no audience, because the chart asks for none. The CLI may print a
warning about that.

### App secrets

`--with-app-secrets` is for a release with both `kei.enabled=true` and
`vault.enabled=true`. It adds a second policy per job, `pedro-bots-<job>-apps`,
for the paths the chart injects:

| Job | Paths |
|---|---|
| monitor, suggest, social, cfp (not the Twitch bot) | `secret/data/apps/redditwatch`, `secret/data/apps/discord`, `secret/data/apps/supabase` |

The chart injects all three into every job, and a pod does not start if it may
not read one. Use the same flag on every later run: without it, `--check`
reports the roles as different and `--apply --update` takes the app policies off
them.

### Undo by hand

The script never deletes. Remove the roles first, then the policies. New pods of
that job or bot cannot start afterwards while Kei is on in its chart, so turn it
off there first. The same commands work with `vault`.

```bash
bao delete auth/kubernetes/role/pedro-bots-monitor
bao policy delete pedro-bots-monitor
bao policy delete pedro-bots-monitor-apps     # only with --with-app-secrets
```

Repeat for `suggest`, `social` and `cfp`. For the Twitch bot both names are
`pedro-twitch`, and it has no `-apps` policy. To restore something `--update`
overwrote, use the `-` lines of the diff it printed.

### Tests

```bash
scripts/kei/setup-openbao-roles_test.sh       # fake bao, contacts no server
```
