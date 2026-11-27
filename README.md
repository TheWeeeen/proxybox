# proxybox

Run any Linux application inside a network sandbox where **all** of its traffic goes through one
proxy — without touching the application, without `LD_PRELOAD`, without `HTTP_PROXY` variables.

```
proxybox up --upstream socks5://user:pass@proxy.example.com:1080
proxybox run -- curl -s https://api.ipify.org
```

Works for anything: dynamically linked programs that ignore proxy env vars, Go/Rust static
binaries, `git`, `npm`, GUI apps, scripts that hardcode their own network stack.

## How it works

```
  app  ──►  netns "proxybox"  ──►  tun0  ──►  sing-box (inside the netns)
                                                   │
                                                   └──► upstream: socks5 / http (+auth)
                                     │
                                     └── only the proxy server address is reachable
                                         from the namespace (nft guard)
```

1. A dedicated network namespace `proxybox` gets a veth pair to the host. Nothing else.
2. `sing-box` runs **inside** the namespace with a `tun` inbound and `auto_route`. Policy routing
   (`ip rule` + a private routing table) sends every packet from the namespace into the tun, so the
   application needs no cooperation at all.
3. The single outbound is your proxy. DNS is hijacked (any `:53` query) and resolved over DoH
   **through the same proxy**, so lookups cannot leak.
4. The proxy's own address is excluded from the tun (`route_exclude_address`) so the uplink does not
   loop back into itself.
5. A small nftables guard (`ip proxyguard`) lets the namespace reach **only the proxy IP**. If
   sing-box dies, the sandbox loses the network entirely instead of silently leaking direct traffic
   (fail-closed).
6. A local proxy bound to `127.0.0.1` is bridged automatically: a tiny second sing-box listens on
   the host side of the veth and forwards into the loopback proxy.

Overhead: one `sing-box` process, ~50–60 MB RSS.

## Requirements

- Linux with network namespaces, nftables, `iproute2`
- root (namespaces, nft, routing rules)
- [`sing-box`](https://sing-box.sagernet.org/) 1.11+ in `PATH`
- optional: `ufw` (rules are added automatically when it is detected), `bubblewrap` for `--fs`

## Usage

```bash
proxybox up --upstream socks5://user:pass@host:port      # bring the sandbox up
proxybox up --upstream http://user:pass@host:3128        # http proxies work too
PROXYBOX_UPSTREAM=socks5://host:1080 proxybox up         # or via env (keeps creds out of shell history)

proxybox run -- curl -s https://api.ipify.org            # run one command inside
proxybox run -- ./build.sh
proxybox run -b -- ./untrusted-binary                    # + bubblewrap filesystem sandbox
proxybox shell                                           # interactive shell inside
proxybox ip                                              # exit IP as seen from inside
proxybox status
proxybox down                                            # remove netns, veth, nft tables, routes
```

Changing the upstream restarts `sing-box` automatically (the config hash is compared).

### Configuration

| Variable | Default | Meaning |
|---|---|---|
| `PROXYBOX_UPSTREAM` | — | `socks5://[user:pass@]host:port` or `http://…` |
| `PB_NS` | `proxybox` | namespace name |
| `PB_SUBNET` | `10.214.0.0/30` | veth subnet (must not overlap existing interfaces/namespaces) |
| `PB_TUN_ADDR` | `172.19.0.1/30` | tun address inside the namespace |
| `PB_MTU` | `9000` | tun MTU |
| `PB_UDP` | `reject` | `allow` forwards UDP through the proxy (needs socks5 UDP support) |
| `PB_STATE` | `/run/proxybox` | state dir (configs, pid files, logs; configs are mode 600) |

### Filesystem isolation is optional

By default the application sees the whole filesystem — the sandbox is about **network**, not files.
`proxybox run -b` adds a bubblewrap layer (read-only `/`, tmpfs `/tmp`, private user namespace,
`/proc`, `/dev`), which is enough for most CLI tools but not a substitute for a VM.

## Design notes / pitfalls

- **No `tproxy`.** A transparent-proxy setup (`nft tproxy` + `ip rule` + local routing table) looks
  simpler, but packets redirected to a non-local destination then have to pass the host firewall's
  `INPUT` chain; with a default-deny firewall they vanish silently and it is painful to debug. The
  tun-inside-the-namespace design keeps all of that inside the namespace.
- **The proxy is the only reachable address.** The nft guard drops everything else leaving the veth,
  so a crashed proxy cannot turn into "direct traffic".
- **UDP is rejected by default.** Many socks5 proxies have no UDP ASSOCIATE; rejecting UDP makes
  QUIC fail fast so clients fall back to TCP instead of hanging. `--udp` / `PB_UDP=allow` enables
  forwarding.
- **IPv6 is disabled inside the namespace** (v4-only proxying is the common case).
- **Loopback proxies need the bridge.** Inside the namespace `127.0.0.1` is the namespace itself, so
  a proxy listening on the host's loopback is reached through a veth listener instead.
- **Subnet collisions.** Two namespaces cannot share one `/30`; the script refuses to attach to an
  interface that already exists with a different peer.
- Secrets live in the state dir (`$PB_STATE/ns.json`, `gw.json`, `upstream`) — mode `600`.

## Verification performed

On a Debian 13 VPS with `sing-box` 1.14:

- `curl`, `node` (own TLS stack), `git ls-remote` all succeed inside the sandbox; exit IP equals the
  upstream's exit IP;
- killing `sing-box` inside the namespace drops the network entirely (guard counter grows, no
  direct leak);
- killing the upstream (or the loopback bridge) makes every request fail;
- a remote upstream is reached through the host (masquerade) and bypasses the tun correctly;
- `proxybox down` leaves no namespaces, links, nft tables or resolver files behind.

## License

MIT
