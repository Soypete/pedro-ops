# Cluster VIP and LAN addresses

Status on 2026-12-18: **the VIP address is not chosen yet.** The plan is a free
address on the home LAN. Nothing in the cluster uses a VIP today; the API is
served from blue1's own address.

## What the VIP is for

Foundry's k3s networking design needs one shared address for the Kubernetes API.
kube-vip holds it on blue1 and announces it on the LAN, and nodes join through
`https://<VIP>:6443`. If control-plane nodes are added later, the address moves
between them.

## Why the router's DHCP range matters

The router (`192.168.1.1`) hands out LAN addresses automatically from its DHCP
range. It does not know about the VIP. If the VIP is inside that range and not
excluded, the router can give the same address to a phone or a TV. Two devices
then answer for one address, and nodes lose the API at random.

The VIP must therefore be outside the range, or excluded from it on the router.

## LAN addresses to protect

All three nodes also get their addresses from the router by DHCP. Reserve them on
the router, unless that is already done, so they do not change:

| Node | Address | MAC |
|------|---------|-----|
| blue1 | 192.168.1.185 | `e8:ff:1e:d0:ac:1e` |
| blue2 | 192.168.1.97 | `e8:ff:1e:d0:a8:70` |
| refurb | 192.168.1.253 | `d8:9e:f3:01:0d:bc` |

The router leased `.253` to refurb, so its range may cover most of the subnet. Do
not assume that high addresses are free.

Checked from blue1 on 2026-12-18:
- `.240` and `.241` are in use by other devices.
- `.242` to `.245` and `.250` did not answer ping. A device that is asleep would
  not answer either, so this does not prove they are free.

| To fill in | Value |
|------------|-------|
| Router DHCP range | not recorded yet |
| Node reservations on the router | not recorded yet |
| Chosen VIP | not chosen yet |

## Tried: a Tailscale address as the VIP

On 2026-12-17 we tried to keep the VIP on Tailscale, at `100.118.20.111`:

| Node | Command |
|------|---------|
| blue1 | `tailscale set --advertise-routes=100.118.20.111/32` |
| blue2, refurb | `tailscale set --accept-routes` |

Tailscale accepted the command, and its control server received the route, but the
route never became active and the admin console showed no subnet to approve. The
likely reason is that Tailscale reserves `100.64.0.0/10` for device addresses. We
found no documentation that confirms this.

These settings are still on the nodes and have no effect. To undo them:

```bash
ssh root@100.81.89.62  'tailscale set --advertise-routes='     # blue1
ssh root@100.125.196.1 'tailscale set --accept-routes=false'   # blue2
ssh root@100.70.90.12  'tailscale set --accept-routes=false'   # refurb
```

Turn accept-routes off before any device advertises `192.168.1.0/24`. Otherwise
blue2 and refurb could send their LAN traffic through Tailscale.

## Remote access

Remote access does not need the VIP. Use blue1's own Tailscale address:
`https://100.81.89.62:6443`.

## Before switching to the new VIP

1. Record the DHCP range above, and reserve the node addresses.
2. Choose the VIP and exclude it on the router.
3. In `~/.foundry/stack.yaml`, set `cluster.vip`, replace `100.118.20.111` in the
   k3s `tls_san` list, and remove `allow_cgnat_vip`.
4. Pick a quiet time. Applying it restarts K3s, so the API goes down briefly.
