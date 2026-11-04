#!/bin/zsh
# Installs boilerdown as a root LaunchDaemon (starts now and at every boot).
# Usage: sudo ./install.sh        Re-run to upgrade; your config is kept.
set -e
(( EUID == 0 )) || { print -u2 "run with sudo: sudo $0"; exit 1 }
cd ${0:A:h}

PREFIX=/usr/local/boilerdown
LOGDIR=/Library/Logs/boilerdown
LABEL=local.boilerdown
PLIST=/Library/LaunchDaemons/$LABEL.plist

# Stop the old copy first; it removes its pins on the way out.
if launchctl print system/$LABEL >/dev/null 2>&1; then
  launchctl bootout system/$LABEL || true
  for i in {1..20}; do launchctl print system/$LABEL >/dev/null 2>&1 || break; sleep 0.5; done
fi

# Migrate an install made under the old name: stop it (it unpins on the way
# out), keep its logs, recorded silences, remembered routers and config.
OLD=gatewaypin
if launchctl print system/local.$OLD >/dev/null 2>&1; then
  launchctl bootout system/local.$OLD || true
  for i in {1..20}; do launchctl print system/local.$OLD >/dev/null 2>&1 || break; sleep 0.5; done
fi
if [[ -d /Library/Logs/$OLD && ! -e $LOGDIR ]]; then mv /Library/Logs/$OLD $LOGDIR; fi
if [[ -r /usr/local/$OLD/config && ! -e $PREFIX/config ]]; then
  install -d -o root -g wheel -m 755 $PREFIX
  sed "s/$OLD/boilerdown/g" /usr/local/$OLD/config > $PREFIX/config
  chown root:wheel $PREFIX/config
  chmod 644 $PREFIX/config
fi
rm -rf /usr/local/$OLD
rm -f /Library/LaunchDaemons/local.$OLD.plist /usr/local/bin/$OLD

install -d -o root -g wheel -m 755 $PREFIX $LOGDIR
rm -f $LOGDIR/baseline $LOGDIR/first_start $LOGDIR/protected   # leftovers from removed stats
clang -O2 -Wall -o $PREFIX/gwprobe gwprobe.c
chown root:wheel $PREFIX/gwprobe
chmod 755 $PREFIX/gwprobe
install -o root -g wheel -m 755 boilerdownd boilerdown $PREFIX/
[[ -e $PREFIX/config ]] || install -o root -g wheel -m 644 config.default $PREFIX/config
mkdir -p /usr/local/bin
ln -sf $PREFIX/boilerdown /usr/local/bin/boilerdown

cat > $PLIST <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/zsh</string><string>$PREFIX/boilerdownd</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardErrorPath</key><string>$LOGDIR/stderr.log</string>
</dict>
</plist>
EOF
chown root:wheel $PLIST
chmod 644 $PLIST
launchctl bootstrap system $PLIST

# Wait for the new daemon's first state update (not the old copy's final one).
for i in {1..30}; do
  pid=$(launchctl print system/$LABEL 2>/dev/null | awk '$1 == "pid" {print $3; exit}')
  [[ -n $pid ]] && grep -qx "pid=$pid" $LOGDIR/state 2>/dev/null && break
  sleep 0.5
done
print "installed. current status:\n"
$PREFIX/boilerdown status || true
