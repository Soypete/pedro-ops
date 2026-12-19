# Cluster VIP

The cluster VIP is not chosen yet. It will be a free address on the LAN. Nothing
in the cluster uses a VIP today; the API is served from blue1's own address.

## What the VIP is for

Foundry's k3s networking design needs one shared address for the Kubernetes API.
kube-vip holds it on the control plane and announces it on the LAN, and nodes
join through `https://<VIP>:6443`.

## Choosing it

- It must not belong to any device.
- It must be outside the router's DHCP range, or excluded from it. Otherwise the
  router can give the same address to another device.
- It should not be a Tailscale (`100.64.0.0/10`) address. We tried advertising one
  as a `/32` route, and the route never became active.

Router settings, DHCP ranges and hardware addresses are kept out of this public
repository.

## Remote access

Remote access does not need the VIP. Use the control plane's own Tailscale address.

## Before switching

1. Reserve the node addresses on the router.
2. Choose the VIP and exclude it on the router.
3. In `~/.foundry/stack.yaml`, set `cluster.vip`, update the k3s `tls_san` list,
   and remove `allow_cgnat_vip`.
4. Pick a quiet time. Applying it restarts K3s, so the API goes down briefly.
