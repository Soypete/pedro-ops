# Cluster VIP

The Kubernetes API has its own address on the tailnet, separate from any node:

    https://k8s-api.tail6fbc5.ts.net:6443

It is a Tailscale Service called `svc:k8s-api`, on port 6443. Tailscale assigns
its address and sends traffic to the control planes that offer it. Today that is
only blue1, so the API is still down when blue1 is down. The address stays the
same if more control planes are added.

It carries only the Kubernetes API. Web traffic does not use it.

## How it is set up

Foundry creates it, from this setting in `~/.foundry/stack.yaml`:

```yaml
cluster:
    vip_provider: tailscale
```

This needs the Foundry build from [Soypete/foundry#45](https://github.com/Soypete/foundry/pull/45)
until that is released.

| Command | What it does |
|---|---|
| `foundry cluster api-vip --dry-run` | Shows what would change |
| `foundry cluster api-vip` | Creates the service and approves the control planes. Does not touch K3s |
| `foundry component install k3s` | Also adds the address to the API certificate. Restarts K3s if it is missing |

Foundry writes the assigned address to `cluster.vip`. Do not choose one by hand:
an address that Tailscale did not assign does not work.

## Before running `component install k3s`

- The K3s tokens in OpenBAO must match the ones the cluster runs with. Foundry
  stops if they differ.
- Back up `stack.yaml`, the K3s service file on the control plane, and etcd
  (`k3s etcd-snapshot save`).

## If the address stops working

Use the control plane's own Tailscale address, which is in the API certificate:
`kubectl --server=https://100.81.89.62:6443 get nodes`.
