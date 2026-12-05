# boilerdown

boilerdown keeps a Mac connected when its gateway stops answering ARP or IPv6 Neighbor Discovery requests but continues forwarding traffic. It installs a permanent neighbor entry for the gateway so the kernel can keep sending traffic during the silence.

## Use

Install from a trusted copy of this project with the macOS Command Line Tools available.

~~~sh
sudo ./install.sh                         # build, install, start or upgrade
boilerdown                                # pin state and silence statistics
boilerdown events 50
boilerdown log
sudo /usr/local/boilerdown/boilerdown pause
sudo /usr/local/boilerdown/boilerdown resume
sudo /usr/local/boilerdown/boilerdown uninstall
~~~

Use the root-owned absolute path for administrative commands. The convenience shortcut for ordinary users lives in a directory that package managers or other users may control. Upgrades preserve settings and history. Uninstall keeps logs and any extra files you added to the installation directory.

## How it works

The root LaunchDaemon discovers IPv4 and IPv6 gateways independently. It starts their raw BPF probes together and aims for one pass per second. Gateway and reachability timeouts can extend a pass. A pause takes effect on the next pass.

The daemon validates each answer and checks the permanent entry in the kernel. By default it pins HSRP, VRRP and GLBP virtual addresses. Set `PIN_ANY=1` in `/usr/local/boilerdown/config` to also pin ordinary gateway MACs. On round-robin GLBP, it keeps the current forwarder while that address continues to appear in replies. An ineligible gateway is checked again after 30 seconds.

boilerdown records which entries it owns. Changing networks, pausing, stopping or uninstalling releases those entries. If cleanup fails, the record survives for retry. Permanent entries installed by another service or administrator stay under their control.

On a recognized Wi-Fi attachment the daemon can pin a silent gateway from memory. The cache key includes the interface, subnet, gateway and a usable access-point address or network UUID supplied by macOS. On an unidentified attachment, or after upgrading from the old cache format, it waits for a fresh answer before learning a pin. A safety release also expires the remembered MAC.

If a VPN owns the IPv4 default route, boilerdown can monitor a single identifiable physical DHCP uplink. During a silence it checks TCP/443 to 1.1.1.1 and 8.8.8.8, or their IPv6 equivalents. A check runs only when its ordinary route uses the monitored gateway, and its socket is bound to that interface. If routing is ambiguous, the result is unknown. After `SAFETY_SECS` without verified reachability while silent, boilerdown releases its pin and lets macOS resolve the gateway again. The same safeguard applies if the local packet probe fails while boilerdown owns a pin. Status identifies those failures as probe errors.

## Events and statistics

`/Library/Logs/boilerdown/events.tsv` contains eight tab-separated fields in their original order. They are start epoch, local start time, family, interface, gateway, duration in seconds, outcome, and successful/completed reachability checks. A qualifying episode is recorded on recovery, disconnection, pause or shutdown.

| Outcome | Measurement |
|---|---|
| `rode-out` | A permanent pin was verified and reachability succeeded at every check during the silence. |
| `partial` | Some checks succeeded, with intermittent reachability or pin coverage. |
| `outage` | A pin was verified during the episode and all completed checks failed for that address family. |
| `unprotected` | No check had a verified pin. |
| `unknown` | A pin was verified during the episode and at least one reachability result was inconclusive. |

Status reports silence counts, longest silence and outages per address family for today, the last seven days and all time. The `outage episodes` row counts overlapping IPv4 and IPv6 outages once. These measurements describe the monitored paths. A `rode-out` record alone cannot establish that an unpinned Mac would have lost connectivity.

Detailed history is retained for the all-time statistics. By default local users can read it. Set `PRIVATE_HISTORY=1` and restart the daemon to restrict the log directory, which contains timestamps, network addresses and remembered gateways, to root.

## Verification

Run `zsh test/run.zsh` as an ordinary user for the mocked daemon and CLI scenarios and the native packet checks. Run `python3 test/install.py` for installation, rollback, migration and uninstall in a temporary directory.
