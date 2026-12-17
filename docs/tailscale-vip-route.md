# Tailscale route for the cluster VIP

Changed on 2026-12-17. This is a manual change on the nodes, outside Kubernetes
and outside Foundry. Foundry does not manage Tailscale routes.

## Why

Upstream Foundry's k3s networking design (the `foundry-vip` interface) makes the
cluster VIP required. kube-vip puts the VIP on a `foundry-vip` interface attached
to blue1's Ethernet card. The cluster API is then reachable at
`https://100.118.20.111:6443`.

pedro-ops keeps a Tailscale address (`100.118.20.111`, with `allow_cgnat_vip: true`)
as its VIP. No tailnet device owns that address, so Tailscale drops traffic for
it unless a node advertises it as a route. ARP on the LAN does not reach the
tailnet.

## What advertising a route does

A Tailscale node can offer to forward traffic for addresses it does not own:
this is a subnet route. blue1 advertises `100.118.20.111/32`. Once the route is
approved, other tailnet devices that accept routes send traffic for
`100.118.20.111` through Tailscale to blue1. kube-vip answers it there.

A device only uses advertised routes when it has accept-routes turned on. On
Linux this is off by default.

## What was changed

| Node | Command | Effect |
|------|---------|--------|
| blue1 | `tailscale set --advertise-routes=100.118.20.111/32` | Offers the VIP route to the tailnet |
| blue2 | `tailscale set --accept-routes` | Uses routes other nodes advertise |
| refurb | `tailscale set --accept-routes` | Uses routes other nodes advertise |

All three nodes run Tailscale 1.104.5. Before the change:
- no node advertised routes
- accept-routes was off on all three
- no other device on the tailnet advertised subnet routes, so accept-routes
  changes no other traffic

## Still required

1. **Approve the route.** In the Tailscale admin console, open Machines, then blue1,
   then Edit route settings, and enable `100.118.20.111/32`. Until then it does
   nothing.

   You could approve it automatically instead, with an `autoApprovers` entry in the
   ACL policy (`k8s/tailscale/acl-policy.json` mirrors the live policy).
2. **kube-vip must hold the VIP.** The address only answers after Foundry's k3s
   reconcile creates `foundry-vip` and deploys kube-vip. Until then, ping gets no
   reply even with the route approved.
3. **Other clients.** Any other Linux machine that reaches the API through the VIP
   also needs `tailscale set --accept-routes`. macOS, iOS and Windows accept
   routes by default.

## Check

```bash
# On blue1: the route is advertised
tailscale debug prefs | grep -A2 AdvertiseRoutes

# From any tailnet device: blue1 serves the route (shown after approval)
tailscale status --json | jq '.Peer[] | select(.HostName=="blue1") | .PrimaryRoutes'

# On blue2 or refurb: the route is installed (after approval)
ip route show table 52 | grep 100.118.20.111
```

## Undo

```bash
ssh root@100.81.89.62 'tailscale set --advertise-routes='      # blue1
ssh root@100.125.196.1 'tailscale set --accept-routes=false'   # blue2
ssh root@100.70.90.12  'tailscale set --accept-routes=false'   # refurb
```

## Limits

- **One VIP holder.** With one control plane, blue1 always holds the VIP. If more
  control planes are added, the route has to move to whichever node holds the
  VIP, and nothing does that automatically yet.
- **Node traffic.** Node-to-node traffic and Flannel still use the LAN
  (192.168.1.x node addresses). Only the API VIP goes over Tailscale.
- **Future LAN subnet routes.** blue2 and refurb now accept routes. If any device
  later advertises the home LAN (for example `192.168.1.0/24`), those nodes will
  send LAN traffic, including node-to-node and Flannel traffic, through Tailscale.
  This happens because Tailscale's routing table is checked before the main one.
  Advertise a homelab subnet that the nodes are not on, or turn accept-routes off
  on the nodes first. Exit nodes such as pedrogpt are not affected: an exit node
  only carries traffic that no more specific route matches.
