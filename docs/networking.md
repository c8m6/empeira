# Networking

Container and VM nodes share one isolated IPv4 peer network with logical DNS names
and arbitrary internal TCP/UDP. They have no unrestricted host-network or Internet
attachment. External traffic requires an explicit TCP grant or allowlisted proxy
policy. IPv6 is disabled; external UDP grants are unsupported.

VM-only [additional dummy/VLAN interfaces](configuration.md#additional-vm-interfaces)
exist entirely inside the guest. They provide ordinary Facter bindings without an
external VLAN attachment or changes to the peer NIC. Their connected
routes must avoid existing guest routes, the workspace subnet,
and transparent redirect source addresses. `/32` is preferred for isolated fact
tests. Empeira verifies and preserves default routes, and refuses foreign device
ownership or dependencies instead of removing them.

```mermaid
flowchart LR
    subgraph Lab[Isolated Empeira workspace]
        C[Container nodes] <--> V[VM nodes]
        C --> D[CoreDNS]
        V --> D
        C --> S[OpenVox Server]
        V --> S
        S --> DB[OpenVoxDB relay and backend] --> PG[PostgreSQL]
        B[Chromium / additional services] <--> C
        B <--> V
        C --> P[Normal / bootstrap proxy]
        V --> P
    end
    D --> G[Workspace gateway: default DROP]
    P --> G
    C -. explicit TCP grant .-> G
    V -. explicit TCP grant .-> G
    G --> External[Permitted DNS / LAN / Internet destinations]
```

The workspace is a cooperative lab, not an adversarial tenant boundary. Privileged
peers can spoof shared-network identities. Engine administrators can inspect
containers and credentials. Use disposable test data and trusted guests.

## Logical network and backend resources

Docker uses an internal bridge with
[isolated gateway mode](https://docs.docker.com/engine/network/port-publishing/#gateway-modes).
Podman uses an internal Netavark bridge with isolation and runtime DNS disabled.
Empeira verifies ownership, driver and isolation before reuse; unsupported or
unverifiable capabilities fail closed.

| CLI host/runtime | VM peer attachment |
| --- | --- |
| Linux/WSL2, rootless Podman | Nonpersistent TAP in the rootless Netavark namespace; capless peer TCP client |
| Linux/WSL2, Docker | Private QEMU Ethernet channel and owned bridge adapter |
| macOS, Podman Machine | QEMU channel through machine SSH and rootless TAP |
| macOS, Docker Desktop | QEMU channel through runtime exec and owned bridge adapter |

One backend factory owns this selection. No host route to container IPs is assumed
on macOS. KVM/HVF and platform-specific wiring require the corresponding
[manual gates](development.md#vm-and-shared-network-prerequisites).
Podman Machine needs one unambiguous active rootless connection and shared canonical
state paths; Empeira never resets the machine or falls back to rootful execution.

The static Go adapter is built from packaged source in an isolated, content-hashed
context by the selected runtime. Go is not a host prerequisite. Packet channels
use private directories/sockets outside the control repository. Adapter helpers
have no control-code mount or credentials; identity, definition and checksum are
verified. VM management uses a separate private VirtIO-Serial channel and no
network NIC, SLIRP forward or TCP listener. Its Unix socket is private to the host
user and bound to the owned QEMU instance. It adds no route or egress exception.

System SSH connects directly through the owned peer attachment to the VM's
verified peer IPv4 and selected guest port (22 by default). Native Podman uses a
capless owned peer client on the existing isolated network;
Docker keeps its existing adapter IP on its local bridge with forwarding disabled.
Podman machine uses its capless staging adapter. TCP binds the observed internal
client IP, with no host route or additional VM NIC. Ownership, attachment and subnet
are verified
before connecting. User SSH needs no management check or authentication and adds
no host publication or additional VM NIC. OpenSSH uses private per-node known-host
state and preserves native connection/authentication errors. See
[SSH and recovery](nodes.md#shell-and-ssh).

The CLI host and engine may have different filesystems. Control/Hiera directories,
server mounts and state must be visible at their canonical paths. Mount probes
inspect visibility without writing markers. Remote-engine path translation is not
implemented. On WSL2, keep source checkouts on the Linux filesystem.

### Address lifetime and recovery

During serialized control-plane allocation, Empeira selects an unused private /24 after checking
host routes and runtime networks. Gateway/DNS/proxy addresses, VM/container leases
and runtime infrastructure allocation use separate pools. There is no fixed global
subnet or user IP/MAC setting. Unknown overlap or ownership fails closed.

A node's IP, MAC and DNS record survive stop/start. Destroy releases its lease and
removes its record, transport and credentials; recreating a name need not reuse its
address. A later VPN route can require workspace recreation. Unsupported inventory
or definition revisions fail closed without migration or automatic adoption.

## One gateway, one direct-egress policy

Every peer uses the owned gateway as its IPv4 default route. Only the gateway has
an external uplink; DNS, proxies, server, database and nodes stay isolated.
The fixed browser UI relay has a separate loopback access path with forwarding off.

`network.egress.nodes` and `network.egress.infrastructure` grant destination
IPv4/TCP-port pairs independently:

```yaml
network:
  egress:
    nodes:
      - host: repository.example.net
        ports: [443]
      - ip: 203.0.113.10
        ports: [443, 8443]
    infrastructure: []
```

The gateway restricts node grants to the reserved VM/container node address ranges
and infrastructure grants to its separate runtime allocation pool. Both directions
of direct connections are source-bound. The shared workspace subnet is never used
as a blanket source for direct grants. Custom gateway images must advertise
`scoped-egress-v1`; an older image fails closed before receiving external access.

Entries have exactly one `host` or `ip`. Hostnames match exactly, without wildcards;
`up` resolves every current A record and replaces the complete policy. IP selectors
bypass DNS and may intentionally permit private LAN/VPN destinations. A different
name sharing an allowed IP is reachable on that port: the firewall cannot distinguish
HTTP Host or TLS SNI. DNS changes require another `up`.

Reconciliation installs DROP before applying complete rules. Removed grants also
revoke existing connections. DNS or firewall failure leaves egress blocked/stopped,
never on unrestricted provider NAT. Policy edits preserve node/gateway identities;
`status --verify` checks actual rules and forwarding, and `up` repairs drift.

CoreDNS alone receives TCP/UDP 53 to its selected resolvers. Proxies alone receive
TCP 80/443 and enforce their destination allowlists. Normal proxy allow rules apply
regardless of target IP range; the temporary authenticated bootstrap proxy retains
its separate private/reserved-address restrictions.
`proxy.nodes.global` does not grant direct egress. Applications choose DIRECT/proxy using
their own settings and `NO_PROXY`; direct/proxy selection has no automatic fallback.
Both explicit hostnames and IPv4 selectors are included only in their own scope's
normal proxy bypass settings. The gateway still permits only their configured TCP ports.
See [proxy policy](proxy.md) for hostname rules and bootstrap destinations.

During bootstrap, a node is excluded from direct egress and normal proxy bindings.
A separate authenticated /32-source-bound proxy installs packages. Cleanup restores
package configuration, removes temporary access/credentials and activates final
runtime policy before enrollment and Puppet. Failed bootstrap stays incomplete.

Normal proxy settings are distinct from that temporary bootstrap transaction.
Managed Puppet processes receive matching uppercase/lowercase HTTP/HTTPS and
NO_PROXY variables inside the privileged guest command, including direct-root VM
management.
APT uses `/etc/apt/apt.conf.d/90-empeira-proxy`; DNF receives an owned block in
the existing `/etc/dnf/dnf.conf` `[main]` section. Direct-egress hosts get native
APT DIRECT entries unless an explicit host setting already exists. Foreign
host-specific APT settings and DNF repository overrides remain unchanged.
Conflicting global settings, modified owned files or unsafe paths fail with a
diagnosis. APT configurations using `#include`/`#clear` require explicit review.
DNF repository `proxy=` disables the inherited proxy; `_none_` retains DNF's
native curl environment semantics (see the [DNF reference](https://dnf.readthedocs.io/en/stable/conf_ref.html#proxy)).
These settings change client routing only; destination grants and isolation stay
under the existing gateway and proxy policies.

## Transparent TCP redirects

`network.redirects` maps exact original IPv4/protocol/port destination tuples to
the current address/port of an owned internal application service. Multiple pairs may share a
service. This supports fixed production endpoints such as PowerDNS APIs without
changing Puppet/Hiera or implementing application logic in Empeira. Configuration
and an example are in [configuration](configuration.md#transparent-tcp-redirects).

Container nodes, Puppet/OpenVox Server and internal services already route external
destinations through the workspace gateway. VM cloud-init installs the same default
route, and peer adapters transport Ethernet without introducing another IP router.
The browser UI relay and the gateway itself are infrastructure endpoints, outside
this source/target contract. Source addresses inside the workspace subnet or in
loopback, link-local, unspecified or multicast/reserved ranges are rejected because
those paths would bypass normal gateway routing.

The optional source protocol defaults to TCP. UDP DNS uses the same translation
path on port 53 to the built-in `coredns`/`dns` service. A fixed virtual endpoint such
as `198.18.0.53` remains independent of the dynamic workspace subnet, without an
interface alias or resolver-file rewrite. Benchmark addresses are restricted to
validated redirect sources; overlapping host/VPN/engine routes fail before mutation.

The gateway applies exact DNAT in its private namespace. Since the destination and
client share a subnet, it also SNATs redirected flows to its internal address so
replies return through the same conntrack translation. The test service sees the
gateway as its client; the original client sees the configured external endpoint.
TCP bytes (including HTTP headers/bodies) and UDP DNS messages are unchanged.
TLS remains end to end
and the application must validate the original endpoint's certificate as usual.
This follows Netfilter's [same-network NAT guidance](https://www.netfilter.org/documentation/HOWTO/NAT-HOWTO-6.html).

Filtering accepts only the configured original pair and the observed internal
target pair in the appropriate direction. It drops other packets for that original
pair before DNS/proxy/direct-egress grants, so a missing target never falls back to
the external IP. Bootstrap nodes remain excluded. Target addresses come from the
existing ownership-checked runtime discovery, with no additional inventory mapping.
CoreDNS retains the peer layout reservation at offset 3 within each dynamic workspace
subnet, keeping existing guest resolver addresses stable. A same-workspace recreation
normally keeps that address. A new workspace
with a different subnet has a different actual CoreDNS IP; the virtual endpoint
remains unchanged. Reconciliation never stores that actual IP in redirect inventory.
Before target recreation, the redirect is blocked; after services start, `up`
refreshes the policy using their current addresses. A target that exits or refuses
connections causes a connection failure. Removing a service still referenced by
configuration fails validation; remove its redirect as part of the same edit.

Reconciliation first installs DROP, installs changed NAT while forwarding is still
blocked, then clears conntrack only inside the owned gateway namespace and activates
the complete filter. Mapping changes therefore revoke old connections, including
previous connections to the original external destination. This also interrupts
other connections passing through that gateway; clients must reconnect. Identical
NAT on repeated `up` preserves connection state. Any apply/capability failure leaves
the gateway blocked/stopped. `status --verify` checks complete filter/NAT rules and forwarding.
No host conntrack, foreign firewall or target container configuration is changed.

The same helper runs in the Linux engine for Docker, rootless Podman, Docker Desktop
and Podman Machine; QEMU peers use the existing adapters. Runtime isolation and
attachment requirements still apply. Custom `images.direct_egress` images must
implement `redirects-capability` (`tcp-udp-redirects-v2` for UDP DNS; legacy
`tcp-redirects-v1` remains valid for TCP-only configuration), the redirect plan and
conntrack invalidation; incompatible images fail explicitly. Native macOS requires
execution of the platform gates before claiming validation.

Redirects do not change DNS, proxy allowlists/environment, `NO_PROXY`, or bootstrap
grants. An application explicitly using a proxy initially connects to that proxy;
it still needs a proxy allowlist entry and receives no automatic direct exception.
Use application-specific DIRECT settings or `curl --noproxy '*'` for direct tests.

## Runtime attachment and privilege boundary

Normal Empeira operation requires no interactive sudo/root. One-time runtime,
TUN and accelerator setup can need administrator privileges.

Containers receive managed routes through short-lived helpers in their owned
network namespace and do not retain `NET_ADMIN`. Docker peer helpers have narrowly
scoped `NET_ADMIN` and `/dev/net/tun`, read-only filesystems and no new privileges.

Docker also requires a short-lived administrative helper in the engine Linux host
network namespace. It has `NET_ADMIN`/`NET_RAW` and installs only two exact owned
bridge/subnet rules: raw acceptance and same-bridge forwarding. It verifies network
labels/ID, bridge name and subnet first, changes no host routes/default policies,
never flushes firewall tables, and removes its exact rules before network deletion.
It mounts no host files, engine socket or PID namespace. This is a real privilege
boundary relying on Docker daemon authorization. Rootless Podman does not use it.
Docker iptables-nft/legacy interfaces are supported; unknown/native nftables-only
engines fail closed. Docker Desktop host-network helper restrictions require
actual platform validation.

Do not attach extra interfaces or restart gateways outside the managed lifecycle.
Cross-workspace subnets, namespaces and bridge rules are distinct, but this shared
network does not protect against a malicious privileged peer.

The gateway recipe uses official Ruby/Alpine and distribution iproute2/iptables
and [conntrack-tools](https://www.netfilter.org/projects/conntrack-tools/)
(Netfilter, GPL-2.0-or-later) packages. The connection tool is a separate executable
in the owned helper, with no host installation or new Ruby dependency. Go/Ruby,
image and package notices are preserved in built images; only
project-owned source/recipes are shipped in Empeira. See
[provenance](configuration.md#control-plane-images-and-provenance).

## DNS and service communication

CoreDNS owns `empeira.internal` service names and node hostnames. Unknown names in
that internal zone never forward externally. Other names use host-derived resolvers:

```yaml
dns:
  upstream:
    mode: host
    servers: []
```

Linux/WSL2 reads the host resolver configuration, including systemd-resolved's
upstream file when needed. macOS reads `scutil --dns` and keeps per-domain routes.
The workspace gateway is IPv4-only, so discovered IPv6 resolvers are ignored, as are
loopback and link-local resolvers. If no usable IPv4 resolver remains, `up` fails with
instructions for an explicit reachable IPv4 override. There is no public fallback resolver.

```yaml
dns:
  upstream:
    mode: explicit
    servers: [10.20.30.53]
  additional_resolver: resolver.empeira.internal
```

The optional additional resolver is queried first for non-Empeira names; NXDOMAIN
or NODATA falls through to the existing upstream. It may be a DNS name or address
and need not be an Empeira service. For a managed service, use its service name
or `<service>.empeira.internal`. `up` requires that service to be enabled and
running, then binds its verified isolated IPv4 address into CoreDNS. Address changes
are reconciled on the next `up`; missing services and self references fail clearly.
External resolver names and IPv4 addresses retain their existing behavior.

Before publishing a changed Corefile, `up` starts a disposable CoreDNS validator
inside the isolated workspace network. It verifies the candidate with a private
TXT generation query, removes the validator, atomically publishes the file and
signals the existing DNS process. Completion requires the same generation answer
from that process. A failed activation restores the previous working Corefile and
reports any failure to verify restoration. Unchanged `up` does not restart or reload
CoreDNS. The validation helper never publishes host ports or attaches to an external
network. Internal names stay authoritative; successful additional-resolver answers
never fall through to the host upstream. `next NXDOMAIN` and `next_on_nodata` apply
only to negative or empty answers, respectively.

VPN/engine routing remains the host's responsibility; flat Linux resolver
files cannot represent every split-DNS route. AAAA queries return NODATA.

### Exact DNS rewrites

`dns.rewrites` redirects an exact external hostname to an enabled internal service:

```yaml
dns:
  rewrites:
    - from: ipam.example.net
      to: api-layer.empeira.internal
    - from: inventory.example.net
      to: api-layer.empeira.internal
```

Both container and VM nodes use the same CoreDNS policy. Sources are normalized
case-insensitively, with an optional trailing root dot. A rule matches only its
source: `child.ipam.example.net` still follows the normal resolver policy, including
host split-DNS routes and the optional additional resolver. Unknown internal names
and configured rewrite lookups never fall back to an external resolver.

CoreDNS uses an exact `rewrite name` rule and the existing authoritative hosts-file
discovery for `empeira.internal`. An A query returns the target service's current
IPv4 address under the original source name, with a one-second TTL. No CNAME record
is created: CNAME queries return NOERROR with no answers for a discovered target.
AAAA queries retain IPv4-only behavior and return NOERROR with no answers. If a
target temporarily has no discovery record, A/CNAME queries return SERVFAIL locally;
AAAA remains empty. `up` rejects targets absent from the enabled service plan.

Adding, changing or removing rules takes effect through `empeira up`, using the
existing Corefile reload and SIGUSR1. CoreDNS and existing nodes keep their
identities and resolver bindings. Hosts-file updates are polled every second, so
service-address changes do not require a CoreDNS restart. Client DNS caches may
delay observations until their cached records expire. Unchanged `up` is idempotent.
Changes to the DNS image or container definition still retain the existing
protection against DNS replacement while nodes exist.

An API Compatibility Layer can therefore simulate several production API names
through one additional service; see the [configuration example](configuration.md#dns-rewrites-for-internal-services).
Only DNS changes. The original HTTP Host, TLS SNI, protocol, port and certificate
checks remain the application's responsibility. Gateway grants and proxy allowlists
are unchanged; a client using an HTTP proxy remains subject to that proxy's policy.

### Recovery after a host or container-engine restart

Start the container engine, then run `empeira up` in the existing workspace.
Stopped containers can report an empty IP address even when their reserved
address is unchanged. Empeira resumes the owned DNS and gateway containers and
verifies their reserved addresses after startup, before continuing reconciliation.
Existing node resolver bindings, container identities, CA and retained volumes
are preserved. A missing or incorrect address after startup fails reconciliation.
Changed DNS images or container definitions still require the existing explicit
replacement workflow; an empty stopped-container address alone does not require
destroying nodes.

### Server and database services

The server is `server.empeira.internal:8140`. PostgreSQL and OpenVoxDB are internal,
with retained volumes and random private database credentials. Readiness verifies
real SQL and database-backed PuppetDB queries.

Puppet/OpenVox Server uses `https://puppetdb.empeira.internal:8081`; internal tools
use `http://puppetdb.empeira.internal:8080`. Both fixed relay listeners forward to
`puppetdb-backend.empeira.internal:8080`. The HTTPS relay has a workspace CA-issued
certificate for terminus compatibility; it does not authenticate clients.
**PuppetDB HTTP is deliberately unauthenticated within the isolated lab.** It is
never host-published; this is not a production deployment recommendation.
PostgreSQL transport TLS is not configured. Normal agent/server/CA TLS and disabled
global autosigning remain intact.

`down` retains CA/database volumes and generated credentials; `destroy` removes
owned persistent data. Missing recorded storage or credentials fails closed.
Preserve state and volumes together for recovery.

## Internal browser and additional services

After `up`, `browser` starts/reuses only Chromium and its fixed UI relay and prints
`https://127.0.0.1:<dynamic-port>/`. It does not start stopped infrastructure.
The relay carries TLS only to the observed browser's port 3001, accepts no arbitrary
forwarding target and disables IP forwarding. Chromium stays isolated and has no
Internet grant from enabling the node proxy; its profile is disposable.

Additional services receive `<name>.empeira.internal` and publish no host ports.
Use internal URLs in Chromium, for example
`http://openvoxview.empeira.internal:5000` or `http://host1:8080`. VM/container peers
are reachable directly at their logical names, with no application exposure matrix.
The UI is accessible to local users who can reach its loopback endpoint.

Image/module acquisition uses the separate [update plane](architecture.md#runtime-and-update-planes),
with native runtime networking and user proxy/registry settings. Those helpers
never join the workspace or start its DNS/proxy/services.
