# boilerdown

Rides out Wi-Fi blackouts on macOS when a gateway intermittently stops answering
ARP (IPv4) and Neighbor Discovery (IPv6) requests but keeps forwarding traffic.
Normally your Mac loses internet for 1–25 s every time it needs to re-learn the
gateway's address. boilerdown pins that address so the Mac never has to ask.

## How it works

`boilerdownd` runs as a root LaunchDaemon and once a second:

1. finds the network you're on (the interface carrying the default route, or
   your Wi-Fi/Ethernet DHCP router when a VPN owns the default route);
2. asks the gateway directly with `gwprobe`, a raw-BPF ARP / Neighbor
   Solicitation probe that bypasses the kernel cache;
3. once the gateway answers, pins its MAC (`arp -S … ifscope`, `ndp -s`), and
   re-pins if macOS drops the entry or the router's MAC changes;
4. when the gateway goes silent, checks TCP/443 reachability to 1.1.1.1 and
   8.8.8.8 (or their IPv6 equivalents) and records the episode.

Pins are removed when you change networks, pause, stop or uninstall. A pin is
also dropped if the internet stays unreachable for `SAFETY_SECS` while the
gateway is silent. By default it only pins virtual-router MACs (HSRP, VRRP,
GLBP), which stay the same across router failover. Set `PIN_ANY=1` in the
config to pin anything. On networks it won't pin (e.g. a home router) it only
re-checks the gateway every 30 s and records nothing.

## Events (`/Library/Logs/boilerdown/events.tsv`)

| outcome | meaning |
|---|---|
| `rode-out` | gateway didn't answer for ≥ `THRESHOLD` probes, but the internet was reachable at every check |
| `partial` | some reachability checks failed during the silence |
| `outage` | the internet was down regardless (e.g. you walked out of coverage) |
| `unprotected` | the silence happened while nothing was pinned |

A `rode-out` silence is **not** a blackout avoided. The router ignores address
requests most of the time, and an unpinned Mac only blacks out when one of its
own occasional re-checks lands in a silence. boilerdown doesn't estimate
blackouts avoided. It reports measured numbers only: router silences (count and
longest; today, 7 days, all time) and real outages.

Each gateway's last-known MAC is kept in `known`, keyed by interface, subnet
and gateway address. When you rejoin a network
whose router isn't answering yet, it is pinned from memory right away.

Columns: start epoch, start time, family, interface, gateway, seconds, outcome,
reachability checks passed/total.

## Use

```
sudo ./install.sh         # build, install, start (re-run to upgrade)
boilerdown                # pin state, silence stats
boilerdown events 50
boilerdown log
sudo boilerdown pause     # unpin and stop probing; `resume` to undo
sudo boilerdown uninstall
```
