# proxybox

Run a Linux application in a network namespace whose only external egress is a SOCKS5
or HTTP CONNECT proxy. Applications use their normal networking APIs without proxy
environment variables or library injection.

## How it works

1. A dedicated network namespace connects to the host through a veth pair. The host
   and namespace use the first and second usable addresses in `PB_SUBNET`.
2. sing-box runs inside the namespace. Its TUN interface and policy routes capture
   application traffic. The proxy endpoint is excluded from the TUN route so
   sing-box can reach it over the veth without routing back into itself.
3. sing-box intercepts DNS on port 53 and resolves it using IPv4 DNS over HTTPS
   through the proxy. The host resolves the upstream hostname during setup.
4. An nftables guard on the host checks packets arriving from the namespace before
   they reach host services or forward to another interface. It permits TCP to
   the configured proxy IP and port. With SOCKS5 UDP enabled, it also permits UDP
   to the same IP because the relay can use a negotiated port. The guard counts
   and drops all other IP traffic even when sing-box stops.
5. A loopback upstream uses a second sing-box process on the host. It listens on
   the host veth IP and forwards to the loopback proxy. A remote upstream uses
   IPv4 forwarding and masquerading. IPv6 is disabled in the namespace.

The proxy endpoint remains reachable directly by design. Commands run as root and
must be trusted with host privileges. The network namespace filters application
traffic and the optional filesystem restrictions apply to the command's view of
the filesystem.

## Requirements

- Linux with network namespaces, veth, TUN and nftables support
- Root access, Bash, standard Linux utilities including `flock` and `setsid`,
  `iproute2`, and `nft`
- [sing-box](https://sing-box.sagernet.org/) 1.12 or later in `PATH`
- `curl` for `ip`, `check` and the optional end-to-end test
- Optional UFW and Bubblewrap

## Usage

Run these commands from a root shell. For a proxy with credentials, enter the URL
at the prompt so it stays out of shell history and command-line arguments.

```bash
read -rs -p 'Proxy URL: ' PROXYBOX_UPSTREAM
printf '\n'
export PROXYBOX_UPSTREAM
./proxybox up
unset PROXYBOX_UPSTREAM

./proxybox run -- curl -fsS https://api.ipify.org
./proxybox run -b -- ./build.sh
./proxybox shell
./proxybox ip
./proxybox status
./proxybox logs
./proxybox check
./proxybox down
```

- `up` creates or repairs the sandbox. With no upstream environment variable it
  uses the URL from the last successful setup. It compares the MD5 of each
  generated sing-box config and restarts the corresponding process when that
  config changes. It starts any missing process.
- `run` and `shell` bring the sandbox up before running the command. `shell` uses
  `$SHELL` or Bash. `run -b` and `run --fs` enable Bubblewrap with a read-only root,
  private user namespace, temporary `/tmp`, and a writable bind of the current
  directory.
- `help` prints the command usage. `ip` prints the IPv4 exit address. `status` shows the namespace, guard and
  sing-box processes. `logs` prints the last 50 lines of the namespace sing-box
  log. A log filter attached to each sing-box process redacts configured credentials.
- `check` makes a short HTTPS request through the sandbox, then binds a second
  request to the veth so it takes the direct route. It requires that request to
  time out and the nftables drop counters to increase. sing-box stays running.
- `down` stops the sandbox processes and removes its namespace, veth, resolver
  override, nftables table and UFW rules. The state directory retains the saved
  upstream, generated configs and logs. Host IPv4 forwarding stays enabled if
  setup enabled it.

With active UFW, proxybox installs input or forwarding rules for the proxy
endpoint. On other setups the nftables guard still applies, and proxybox prints
the traffic to allow if the host firewall filters it.

### Configuration

| Variable | Default | Meaning |
|---|---|---|
| `PROXYBOX_UPSTREAM` | — | `socks5://[user:pass@]host:port` or `http://[user:pass@]host:port`. The host can be an IPv4 address or DNS name. Use percent-encoding for reserved characters in credentials. Credentials support printable ASCII. |
| `PB_NS` | `proxybox` | Namespace name. Interface and nftables table names are derived from it. |
| `PB_SUBNET` | `10.214.0.0/30` | IPv4 network CIDR with at least two usable addresses and no overlap with host routes. |
| `PB_TUN_ADDR` | `172.19.0.1/30` | IPv4 address and prefix for the TUN interface. Its network must be separate from `PB_SUBNET`. |
| `PB_MTU` | `9000` | TUN MTU in bytes. |
| `PB_UDP` | `reject` | `allow` requires SOCKS5 UDP support and a relay on the configured proxy IP. |
| `PB_STATE` | `/run/proxybox` | Absolute path to a private root-owned state directory (mode 700). The saved upstream and generated configs are mode 600. |

Use distinct namespace names, state directories and veth subnets for concurrent
sandboxes. Pass the same namespace name and state directory to every command for
a particular sandbox. Bring a sandbox down before changing its veth subnet.

## Tests

`./tests/run.sh` runs Bash syntax and ShellCheck gates. Setting `PROXYBOX_E2E=1`
and supplying `PROXYBOX_UPSTREAM` also enables a root-only test that creates a
temporary sandbox on the host. It compares the sandbox exit IP with a request
made explicitly through the upstream, stops sing-box and verifies the direct
probe is dropped, and checks that teardown removed the network resources.
Supply an unused `PB_SUBNET` if the default is already in use.

## Notes and known pitfalls

- **No `tproxy`.** A transparent-proxy setup (`nft tproxy` + `ip rule` + a local routing table) looks
  shorter, but redirected packets are then delivered locally and must pass the host firewall's
  `INPUT` chain. With a default-deny firewall they vanish silently, with no ICMP and no counters.
  Keeping the TUN inside the namespace avoids that class of bug entirely.
- **The proxy endpoint is the only reachable address.** Everything else leaving the veth is counted
  and dropped, so a crashed proxy cannot silently turn into direct traffic.
- **UDP is rejected by default.** Many SOCKS5 proxies have no UDP ASSOCIATE; rejecting UDP makes QUIC
  fail fast so clients fall back to TCP instead of hanging. `PB_UDP=allow` forwards it.
- **IPv6 is disabled inside the namespace** (IPv4-only proxying is the common case).
- **Loopback proxies need the bridge.** Inside the namespace `127.0.0.1` is the namespace itself, so a
  proxy on the host loopback is reached through a veth listener instead.
- **`ufw --force allow …` is invalid.** `--force` is accepted only by `delete`, `reset` and `reload`;
  rules must be added without it. Adding a rule also succeeds only in the order
  `allow from <src> to <dst> port <p> proto <tcp>` — `allow in on <if>` cannot be combined with
  `to <addr> port <p>` on current ufw.
- **Subnet collisions.** Two namespaces cannot share one `/30`; setup refuses subnets that overlap an
  existing host route.
- Secrets live in the state directory (`ns.json`, `gw.json`, `upstream`), mode `600`; the state
  directory itself is `700`.

## Verification performed

On Debian 13 with `sing-box` 1.14 (root, ufw active):

- `curl`, `node` (its own TLS stack) and `git ls-remote` all succeed inside the sandbox, and the exit
  IP equals the upstream's exit IP;
- with `sing-box` stopped, the direct probe is dropped and the guard counters increase — no leak;
- `proxybox check` and `PROXYBOX_E2E=1 ./tests/run.sh` pass end to end;
- `proxybox down` leaves no namespace, veth, nftables table, resolver file or ufw rule behind.

## License

MIT
