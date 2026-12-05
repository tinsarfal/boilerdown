#!/bin/zsh
# Drives boilerdownd through scripted network timelines using the mocks in
# mockbin/ (no root, no real network changes). Usage: zsh test/run.zsh
HERE=${0:A:h}
ROOT=${HERE:h}
fails=0
unsetopt BG_NICE
(( EUID != 0 )) || { print -u2 'Run the mock tests as an ordinary user.'; exit 1; }
SUITE=$(mktemp -d) || exit 1
trap 'rm -rf -- "$SUITE"' EXIT

# Scenario columns: tick net arp ns reach4 reach6 flag
#   net:  A campus (HSRP MACs) | B home (plain MAC) | V VPN owns default route | N offline
#   probe: ok | alt (router answers with another MAC) | miss | err
#   flag: P pause | R resume | X system flushes pins | -
run_scenario() {  # run_scenario <name> <maxticks> <config> <scenario>
  export MOCK=$SUITE/$1
  mkdir -p $MOCK/prefix $MOCK/logs
  print 0 > $MOCK/tick
  print -r -- $3 > $MOCK/prefix/config
  print -r -- $4 > $MOCK/scenario
  [[ -n ${PRESTATE:-} ]] && print -r -- $PRESTATE > $MOCK/logs/state
  [[ -n ${PREPIN:-} ]] && print -r -- $PREPIN > $MOCK/arp.pin
  [[ -n ${PREFOREIGN:-} ]] && print -r -- "$PREFOREIGN" > "$MOCK/arp.foreign"
  [[ -n ${PREKNOWN:-} ]] && print -r -- $PREKNOWN > $MOCK/logs/known
  [[ -n ${PREOWNED:-} ]] && print -r -- $PREOWNED > $MOCK/logs/owned4
  PATH=$HERE/mockbin:$PATH BOILERDOWN_PREFIX=$MOCK/prefix BOILERDOWN_LOGDIR=$MOCK/logs \
    BOILERDOWN_PROBE=${HELPER:-$HERE/mockbin/gwprobe} BOILERDOWN_TICK=0.01 BOILERDOWN_MAXTICKS=$2 \
    zsh $ROOT/boilerdownd
  local rc=$?
  print "== $1 (exit $rc)"
  if (( rc != 0 )); then (( fails++ )); fi
}

check() {  # check <description> <command...>
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then print "  ok    $d"; else print "  FAIL  $d"; (( fails++ )); fi
}
logged() { grep -qF -- "$1" $MOCK/logs/daemon.log }
count() { (( $(grep -cF -- "$1" $MOCK/logs/daemon.log) == $2 )) }
event() { awk -F'\t' -v n=$1 -v f=$2 -v o=$3 -v r=$4 'NR == n && $3 == f && $7 == o && $8 == r {ok=1} END {exit !ok}' $MOCK/logs/events.tsv }
nevents() { (( $(wc -l < $MOCK/logs/events.tsv) == $1 )) }

run_scenario main 26 'SAFETY_SECS=1000' "\
1 A ok ok ok ok -
3 A miss ok ok ok -
6 A ok ok ok ok -
7 A miss ok ok ok -
8 A ok ok ok ok -
9 A ok miss ok fail -
11 A ok ok ok ok -
12 A alt ok ok ok -
13 A ok ok ok ok -
14 A ok ok ok ok X
15 A ok ok ok ok -
16 A ok ok ok ok P
17 A miss ok fail ok -
18 A ok ok ok ok R
19 B ok ok ok ok -
20 B miss ok fail ok -
22 B ok ok ok ok -
23 V ok ok ok ok -
24 N - - - - -
25 A ok err ok ok -
26 A ok ok ok ok -"
check "pins IPv4 gateway to its HSRP MAC" logged "pinned IPv4 gateway 100.70.48.1 -> 00:00:0c:9f:f6:a4 on en0"
check "pins IPv6 router to its HSRPv6 MAC" logged "pinned IPv6 gateway fe80::5:73ff:fea0:708%en0 -> 00:05:73:a0:07:08"
check "3-probe IPv4 silence with internet up = rode-out 3/3" event 1 IPv4 rode-out 3/3
check "single missed probe is not an event" nevents 2
check "IPv6 silence with internet down = outage 0/2" event 2 IPv6 outage 0/2
check "re-pins when router answers with a new MAC" logged "now answers as 00:00:0c:9f:f6:a5"
check "re-pins after the system flushes pins (v4+v6)" count "was removed by the system; re-pinning" 2
check "pause removes pins, probing stops" logged "paused"
check "resume pins again" logged "resumed"
check "refuses non-virtual MAC on home network" logged "not pinning IPv4 gateway 192.168.1.1 (a4:2b:b0:11:22:33)"
check "ineligible gateway: no silence events, probed only every 30 s" test $(grep -c "gwprobe arp en0 192.168.1.1" $MOCK/calls.log) -eq 1
check "VPN default route falls back to en0's DHCP router" logged "network: en0|100.70.48.1|100.70.51.224"
check "offline = network none" logged "network: none"
check "probe errors are logged" logged "probe error (IPv6, rc=2): gwprobe: boom"
check "no pins left after shutdown (arp)" test ! -e $MOCK/arp.pin
check "no pins left after shutdown (ndp)" test ! -e $MOCK/ndp.pin
check "stopped cleanly" logged "stopped"
check "IPv6 probe gets the scoped router address" grep -qF "gwprobe ns en0 fe80::5:73ff:fea0:708%en0" $MOCK/calls.log
STATUS=$(BOILERDOWN_LOGDIR=$MOCK/logs BOILERDOWN_PREFIX=$MOCK/prefix zsh $ROOT/boilerdown)
check "stats header" grep -qE "^router silences +today +7 days +all time$" <<< "$STATUS"
check "IPv4 silence count in every window" grep -qE "^  IPv4  count +1 +1 +1$" <<< "$STATUS"
check "IPv6 silence count in every window" grep -qE "^  IPv6  count +1 +1 +1$" <<< "$STATUS"
check "outage episodes counted" grep -qE "^outage episodes +1 +1 +1$" <<< "$STATUS"
check "status has no estimate lines" test -z "$(grep -E '^(est. blackouts|time protected)' <<< "$STATUS")"
check "status immediately reports clean shutdown" grep -q "^boilerdown: stopped" <<< "$STATUS"
check "status has no recent list, total-silent row or outage note" test -z "$(grep -E 'recent:|total silent|pin could not help' <<< "$STATUS")"
print "  -- status CLI output:"
BOILERDOWN_LOGDIR=$MOCK/logs BOILERDOWN_PREFIX=$MOCK/prefix zsh $ROOT/boilerdown status | sed 's/^/     /'
MAIN=$MOCK

run_scenario safety 4 'SAFETY_SECS=0' "\
1 A ok ok ok ok -
2 A miss ok fail ok -
4 A ok ok ok ok -"
check "drops pin when silent and unreachable past SAFETY_SECS" logged "dropping pin as a precaution"
check "re-pins once the router answers again" count "pinned IPv4 gateway 100.70.48.1 -> 00:00:0c:9f:f6:a4 on en0" 2
check "records that episode as an outage" event 1 IPv4 outage 0/2
check "safety drop is not undone by the remembered MAC" count "remembered" 0
check "remembers MACs that answered on this attachment" grep -qF "en0|100.70.48.0/20|100.70.48.1|ap-02:00:00:00:00:0a 00:00:0c:9f:f6:a4" $MOCK/logs/known

PREKNOWN="en0|100.70.48.0/20|fe80::5:73ff:fea0:708%en0|ap-02:00:00:00:00:0a 00:05:73:a0:07:08" run_scenario memory 3 '' "1 A ok miss ok ok -"
check "pins a silent router from memory" logged "pinned IPv6 gateway fe80::5:73ff:fea0:708%en0 -> 00:05:73:a0:07:08 on en0 (remembered"
check "pinned from memory only once" count "remembered" 1
check "memory pin removed on shutdown" test ! -e $MOCK/ndp.pin

PREKNOWN="en0|192.168.1.0/24|192.168.1.1|ap-02:00:00:00:00:0b a4:2b:b0:11:22:33" run_scenario memory-nonvirtual 3 '' "1 B miss miss ok ok -"
check "does not pin a remembered non-virtual MAC" count "remembered" 0

PREKNOWN="en0|10.9.0.0/16|100.70.48.1|ap-02:00:00:00:00:0a 00:00:5e:00:01:07" run_scenario memory-other-subnet 3 '' "1 A miss miss ok ok -"
check "memory from another subnet with the same gateway IP is not used" count "remembered" 0

PREKNOWN='en0|100.70.48.0/20|100.70.48.1|ap-02:00:00:00:00:0a incomplete' run_scenario incomplete-cache 3 $'IPV6=0\nPIN_ANY=1' "1 A miss ok ok ok -
2 A ok ok ok ok -"
check "an incomplete cache record cannot prevent fresh gateway learning" grep -qx 'pin4=00:00:0c:9f:f6:a4' "$MOCK/state.2"

run_scenario flush-while-silent 6 'SAFETY_SECS=1000' "\
1 A ok ok ok ok -
3 A ok miss ok ok X
4 A ok miss ok ok -"
check "restores an IPv6 pin the system removed while the router is silent" logged "IPv6 pin for fe80::5:73ff:fea0:708%en0 was removed by the system; re-pinning"
check "restores the IPv4 pin too" logged "IPv4 pin for 100.70.48.1 was removed by the system; re-pinning"
check "restored IPv6 pin uses the pinned MAC" test $(grep -c "ndp -s fe80::5:73ff:fea0:708%en0 00:05:73:a0:07:08" $MOCK/calls.log) -eq 2

PRESTATE=$'pin4=00:00:0c:9f:f6:a4\npingw4=100.70.48.1\npinif4=en0' PREPIN="100.70.48.1 00:00:0c:9f:f6:a4" \
  run_scenario stale 1 '' "1 N - - - - -"
check "reconciles pins left by a crashed run" logged "reconciled stale IPv4 pin"
check "stale pin really deleted" test ! -e $MOCK/arp.pin

run_scenario policy 4 'IPV6=0' "1 A ok ok ok ok -
2 A plain ok ok ok -
3 A miss ok ok ok -"
check "a replacement hardware MAC releases the virtual pin" grep -qx 'pin4=' "$MOCK/state.2"
check "refusal clears the previously remembered MAC" test ! -s "$MOCK/logs/known"
check "refused MAC is never installed" test "$(grep -c 'arp -s .*a4:2b' "$MOCK/calls.log")" -eq 0
run_scenario becomes-eligible 4 'IPV6=0' "1 A plain ok ok ok -
2 A ok ok ok ok L
3 A miss ok ok ok -"
check "an eligible replacement clears the refusal" grep -qx 'refused4=' "$MOCK/state.2"
check "normal monitoring resumes after an eligible replacement" event 1 IPv4 rode-out 2/2

run_scenario pin-any 3 $'IPV6=0\nPIN_ANY=1' "1 A ok ok ok ok -
2 A plain ok ok ok -"
check "PIN_ANY still permits changes to ordinary hardware" grep -qx 'pin4=a4:2b:b0:11:22:33' "$MOCK/state.2"

run_scenario restore-error 4 'IPV6=0' "1 A ok ok ok ok -
2 A miss ok ok ok F
4 A ok ok ok ok -"
check "failed restoration leaves the verified pin empty" grep -qx 'pin4=' "$MOCK/state.2"
check "a failed repair cannot be counted as protected" event 1 IPv4 unprotected 2/2

run_scenario failed-switch 2 'IPV6=0' "1 A ok ok ok ok -
2 A alt ok ok ok F"
check "a confirmed MAC change expires the old cache even if the new pin fails" test ! -s "$MOCK/logs/known"

run_scenario error-after-flush 4 'IPV6=0' "1 A ok ok ok ok -
2 A err ok ok ok -
3 A err ok ok ok X
4 A ok ok ok ok -"
check "a probe error retains a pin that the kernel still confirms" grep -qx 'pin4=00:00:0c:9f:f6:a4' "$MOCK/state.2"
check "a probe error cannot report a flushed pin as installed" grep -qx 'pin4=' "$MOCK/state.3"

run_scenario probe-error-safety 5 $'IPV6=0\nSAFETY_SECS=1' "1 A ok ok ok ok -
2 A err ok ok ok -
3 A err ok fail ok -
4 A err ok fail ok D
5 A ok ok ok ok -"
check "probe errors leave a reachable pin in place" grep -qx 'pin4=00:00:0c:9f:f6:a4' "$MOCK/state.2"
check "persistent probe and connectivity failures release the pin" grep -qx 'pin4=' "$MOCK/state.4"
check "probe errors do not create router silence events" nevents 0

run_scenario cleanup-error 2 'IPV6=0' "1 A ok ok ok ok -
2 A ok ok ok ok K"
check "failed deletion keeps the entry and journal" test -s "$MOCK/logs/owned4"
check "failed deletion is visible in the stopped state" grep -qx 'cleanup4=1' "$MOCK/logs/state"
check "cleanup failure does not log success" count 'unpinned IPv4' 0
print -r -- '3 A ok ok ok ok -' > "$MOCK/row"
check "a later cleanup retries the journal" env PATH="$HERE/mockbin:$PATH" BOILERDOWN_PREFIX="$MOCK/prefix" BOILERDOWN_LOGDIR="$MOCK/logs" zsh "$ROOT/boilerdownd" --cleanup
check "confirmed cleanup retires the journal" test ! -e "$MOCK/logs/owned4"
check "confirmed cleanup removes the mock entry" test ! -e "$MOCK/arp.pin"

PREPIN='100.70.48.1 00:00:0c:9f:f6:a5' PREOWNED='en0 100.70.48.1 00:00:0c:9f:f6:a4' \
  run_scenario externally-managed 2 'IPV6=0' '1 A ok ok ok ok -'
check "an administrator's replacement survives restart and shutdown" grep -qF '00:00:0c:9f:f6:a5' "$MOCK/arp.pin"
check "external permanent entry is never deleted" test "$(grep -c 'arp -n -d' "$MOCK/calls.log")" -eq 0
PREPIN='100.70.48.1 00:00:0c:9f:f6:a4' run_scenario already-permanent 2 'IPV6=0' '1 A ok ok ok ok -'
check "an already correct permanent entry remains externally owned" test -s "$MOCK/arp.pin"
PREFOREIGN='? (100.70.48.1) at 0:0:c:9f:f6:a5 on en0 permanent [ethernet]' run_scenario unscoped 2 'IPV6=0' '1 A ok ok ok ok -'
check "an unscoped permanent route prevents a competing scoped install" test "$(grep -cE '^arp (-s|-n -d)' "$MOCK/calls.log")" -eq 0

run_scenario identical-lans 4 'IPV6=0' "1 A ok ok ok ok -
2 C miss ok ok ok -
4 C ok ok ok ok -"
check "same IP/subnet on another attachment cannot reuse a pin" event 1 IPv4 unprotected 2/2
check "no remembered pin crosses a Wi-Fi roam" count 'remembered' 0
PREKNOWN='en0|100.70.48.0/20|100.70.48.1 00:00:0c:9f:f6:a4' run_scenario ambiguous-legacy 2 'IPV6=0' '1 U miss ok ok ok -'
check "legacy entries require fresh confirmation on an unidentified network" count 'remembered' 0

run_scenario other-route 4 $'IPV6=0\nSAFETY_SECS=0' "1 A ok ok ok ok -
2 A miss ok ok ok T
4 A ok ok ok ok -"
check "reachability never bypasses a different default path" test "$(grep -c '^nc ' "$MOCK/calls.log")" -eq 0
check "unknown routing does not claim a real outage" event 1 IPv4 unknown 0/0
check "indefinitely unverified reachability cannot hold a stale pin" logged 'dropping pin as a precaution'
run_scenario ambiguous-uplinks 2 'IPV6=0' '1 M ok ok ok ok -'
check "ambiguous VPN uplinks are left alone" test ! -s "$MOCK/calls.log"

run_scenario ipv6-only 2 '' '1 I - ok ok ok -'
check "IPv6 operates on IPv6-only links" logged 'pinned IPv6 gateway'
check "IPv6-only monitoring avoids IPv4 probes" test "$(grep -c 'gwprobe arp' "$MOCK/calls.log")" -eq 0
run_scenario disconnect 4 '' "1 A ok ok ok ok -
2 A miss miss fail fail -
4 N - - - - -"
check "disconnect closes the IPv4 event on the previous interface" event 1 IPv4 outage 0/2
check "disconnect closes the IPv6 event" event 2 IPv6 outage 0/2
STATUS=$(BOILERDOWN_LOGDIR=$MOCK/logs zsh "$ROOT/boilerdown")
check "one dual-stack interruption counts once" grep -qE '^outage episodes +1 +1 +1$' <<< "$STATUS"
check "IPv6 event addresses are displayed in full" grep -qF 'fe80::5:73ff:fea0:708%en0' <<< "$(BOILERDOWN_LOGDIR=$MOCK/logs zsh "$ROOT/boilerdown" events 2)"

run_scenario glbp 4 'IPV6=0' "1 A glbp1 ok ok ok -
2 A glbp2 ok ok ok -
3 A glbp1 ok ok ok -
4 A glbp2 ok ok ok -"
check "GLBP round robin retains its active forwarder" test "$(grep -c 'arp -s ' "$MOCK/calls.log")" -eq 1
HELPER=$SUITE/missing run_scenario missing-helper 2 'IPV6=0' '1 A ok ok ok ok -'
check "missing probe is recorded as an error" grep -qx 'probe4=error' "$MOCK/state.1"
check "disabled family is never labeled answering" grep -qx 'probe6=disabled' "$MOCK/state.1"
check "nonstandard probe exit is logged" logged 'probe error (IPv4, rc=127)'

export MOCK=$SUITE/signal
mkdir -p "$MOCK/prefix" "$MOCK/logs"
print 0 > "$MOCK/tick"
print '1 A ok ok ok ok -' > "$MOCK/scenario"
print 'PRIVATE_HISTORY=1' > "$MOCK/prefix/config"
typeset -a runtime=("PATH=$HERE/mockbin:$PATH" "BOILERDOWN_PREFIX=$MOCK/prefix"
  "BOILERDOWN_LOGDIR=$MOCK/logs" "BOILERDOWN_PROBE=$HERE/mockbin/gwprobe")
env "$runtime[@]" BOILERDOWN_MAXTICKS=15 zsh "$ROOT/boilerdownd" & daemon_pid=$!
for i in {1..100}; do
  [[ -f $MOCK/logs/state ]] && grep -q '^pin4=..:' "$MOCK/logs/state" && break
  sleep 0.1
done
check "running daemon reports a verified pin" grep -q '^pin4=..:' "$MOCK/logs/state"
check "private history protects the directory" test "$(stat -f %Lp "$MOCK/logs")" = 700
if env "$runtime[@]" zsh "$ROOT/boilerdownd" --cleanup >/dev/null 2>&1; then (( fails++ )); fi
check "a second instance cannot remove the active daemon's pin" test -s "$MOCK/arp.pin"
kill -TERM "$daemon_pid"
wait "$daemon_pid" || (( fails++ ))
check "SIGTERM writes a stopped heartbeat" grep -qx 'lifecycle=stopped' "$MOCK/logs/state"
check "SIGTERM releases both owned pins" test ! -e "$MOCK/arp.pin" -a ! -e "$MOCK/ndp.pin"

check "native packet tests build" /usr/bin/clang -O2 -Wall -Wextra -Werror "$HERE/packets.c" -o "$SUITE/packets"
check "native ARP and IPv6 packet checks pass" "$SUITE/packets"

print
(( fails )) && { print "$fails FAILED"; exit 1 }
print "all passed"
