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
