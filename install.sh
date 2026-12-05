#!/bin/zsh -f
# Install or upgrade the system LaunchDaemon. Preserve settings and event history.
set -e
(( EUID == 0 )) || { print -u2 "run with sudo: sudo $0"; exit 1; }
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 022
cd "${0:A:h}"
source ./service.zsh

PREFIX=/usr/local/boilerdown
LOGDIR=/Library/Logs/boilerdown
LABEL=local.boilerdown
PLIST=/Library/LaunchDaemons/$LABEL.plist
OLD=/usr/local/gatewaypin
OLDLOG=/Library/Logs/gatewaypin
OLDPLIST=/Library/LaunchDaemons/local.gatewaypin.plist
typeset -a payload=(gwprobe boilerdownd boilerdown service.zsh)
if [[ ! -d /usr/local ]]; then trusted_path /usr; install -d -o root -g wheel -m 755 /usr/local; fi
for p in /usr/local /Library/Logs /Library/LaunchDaemons; do trusted_path "$p"; done
lock_installation
for p in "$PREFIX" "$LOGDIR" "$PLIST" "$OLD" "$OLDLOG" "$OLDPLIST" "$PREFIX/config" "$OLD/config"; do
  if [[ -e $p || -L $p ]]; then trusted_path "$p"; fi
done

stage=$(mktemp -d /usr/local/.boilerdown-install.XXXXXXXX)
rollback=0 active=0 legacy_active=0 moved_logs=0 new_config=0 deploying=0 starting=0
finish_install() {
  local rc=$1 name failed=0
  trap - EXIT HUP INT TERM
  set +e
  if (( rollback )); then
    print -u2 'boilerdown: installation failed; restoring the previous version'
    if (( starting )); then
      # An interrupted first start can already have installed a neighbor entry.
      if ! stop_service "$LABEL" || ! "$PREFIX/boilerdownd" --cleanup; then
        print -u2 -r -- "new service cleanup is pending; previous version kept in $stage/backup"
        exit 1
      fi
    fi
    if (( deploying )); then
      for name in $payload; do
        if [[ -e $stage/backup/$name ]]; then
          cp -p "$stage/backup/$name" "$PREFIX/$name" || failed=1
        else rm -f "$PREFIX/$name" || failed=1; fi
      done
      if (( new_config )); then rm -f "$PREFIX/config" || failed=1; fi
      if [[ -f $stage/backup/plist ]]; then
        cp -p "$stage/backup/plist" "$PLIST" || failed=1
      else rm -f "$PLIST" || failed=1; fi
      if [[ -f $stage/backup/legacy.plist && ! -e $OLDPLIST ]]; then
        cp -p "$stage/backup/legacy.plist" "$OLDPLIST" || failed=1
      fi
      if (( moved_logs )) && [[ -d $LOGDIR && ! -e $OLDLOG ]]; then mv "$LOGDIR" "$OLDLOG" || failed=1; fi
    fi
    if (( ! failed && active )) && ! launchctl print system/$LABEL >/dev/null 2>&1; then
      launchctl bootstrap system "$PLIST" || failed=1
    fi
    if (( ! failed && legacy_active )) && ! launchctl print system/local.gatewaypin >/dev/null 2>&1; then
      launchctl bootstrap system "$OLDPLIST" || failed=1
    fi
  fi
  if (( failed )); then
    print -u2 -r -- "boilerdown: recovery incomplete; backup kept in $stage"
    exit 1
  fi
  rm -rf -- "$stage"
  exit "$rc"
}
trap 'finish_install $?' EXIT
trap 'exit 1' HUP INT TERM
mkdir "$stage/backup"

# Build and validate the complete replacement before interrupting a running copy.
clang -O2 -Wall -Wextra -o "$stage/gwprobe" gwprobe.c
install -m 755 boilerdown boilerdownd "$stage/"
install -m 644 service.zsh "$stage/"
for name in boilerdown boilerdownd service.zsh; do /bin/zsh -fn "$stage/$name"; done
cat > "$stage/plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/zsh</string><string>-f</string><string>$PREFIX/boilerdownd</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardErrorPath</key><string>$LOGDIR/stderr.log</string>
</dict>
</plist>
EOF
plutil -lint "$stage/plist" >/dev/null
for name in $payload; do
  if [[ -e $PREFIX/$name || -L $PREFIX/$name ]]; then
    trusted_path "$PREFIX/$name" || exit 1
    [[ -f $PREFIX/$name ]] || { print -u2 "$PREFIX/$name must be a file"; exit 1; }
    cp -p "$PREFIX/$name" "$stage/backup/$name"
  fi
done
[[ ! -e $PLIST ]] || cp -p "$PLIST" "$stage/backup/plist"
[[ ! -e $OLDPLIST ]] || cp -p "$OLDPLIST" "$stage/backup/legacy.plist"
if [[ -f $PREFIX/config ]]; then
  /bin/zsh -fn "$PREFIX/config"
  "$stage/boilerdownd" --check-config "$PREFIX/config"
elif [[ -f $OLD/config ]]; then
  sed 's/gatewaypin/boilerdown/g' "$OLD/config" > "$stage/config"
else cp config.default "$stage/config"; fi
if [[ -f $stage/config ]]; then
  /bin/zsh -fn "$stage/config"
  "$stage/boilerdownd" --check-config "$stage/config"
fi

if launchctl print system/$LABEL >/dev/null 2>&1; then active=1; fi
if launchctl print system/local.gatewaypin >/dev/null 2>&1; then legacy_active=1; fi
rollback=1
stop_service "$LABEL" || exit 1
stop_service local.gatewaypin || exit 1
deploying=1
if [[ -d $OLDLOG && ! -e $LOGDIR ]]; then moved_logs=1; mv "$OLDLOG" "$LOGDIR"; fi
install -d -o root -g wheel -m 755 "$PREFIX"
if [[ ! -d $LOGDIR ]]; then install -d -o root -g wheel -m 755 "$LOGDIR"; fi
if [[ -f $stage/config ]]; then
  new_config=1
  install -o root -g wheel -m 644 "$stage/config" "$PREFIX/config"
fi
for name in $payload; do mv -f "$stage/$name" "$PREFIX/$name"; done
install -o root -g wheel -m 644 "$stage/plist" "$PLIST"
starting=1
started=$(date +%s)
launchctl bootstrap system "$PLIST"

ready=0
for i in {1..60}; do
  pid=$(launchctl print system/$LABEL 2>/dev/null | awk '$1=="pid" && $3~/^[0-9]+$/ {print $3; exit}')
  if [[ -n $pid && -r $LOGDIR/state ]] && awk -F= -v p="$pid" -v start="$started" '
    $1=="pid" && $2==p {pid=1} $0=="lifecycle=running" {up=1}
    $1=="updated" && $2>=start {fresh=1} END {exit !(pid && up && fresh)}' "$LOGDIR/state"; then
    ready=1
    break
  fi
  sleep 0.25
done
(( ready )) || { print -u2 'boilerdown: new daemon did not publish a running state'; exit 1; }
# Commit a migration only when the old job can no longer start on reboot.
if [[ -e $stage/backup/legacy.plist ]]; then rm -f "$OLDPLIST" || exit 1; fi
rollback=0

# The optional user shortcut may live in a user-writable package-manager bin
# directory. symlink(2) creates exactly this name and never follows a collision.
if [[ ! -e /usr/local/bin && ! -L /usr/local/bin ]]; then mkdir /usr/local/bin; fi
if [[ -L /usr/local/bin/boilerdown && $(readlink /usr/local/bin/boilerdown) == "$PREFIX/boilerdown" ]]; then :
elif ! /usr/bin/env -i /usr/bin/perl -e 'symlink($ARGV[0], $ARGV[1]) or exit 1' "$PREFIX/boilerdown" /usr/local/bin/boilerdown; then
  print -u2 -r -- "shortcut already occupied or unavailable; use $PREFIX/boilerdown"
fi
# Preserve additional user files and the old config when both installs had settings.
if [[ -d $OLD ]]; then
  for name in gwprobe gatewaypind gatewaypin; do rm -f "$OLD/$name"; done
  rmdir "$OLD" 2>/dev/null || true
fi
if [[ -L /usr/local/bin/gatewaypin && $(readlink /usr/local/bin/gatewaypin) == "$OLD/gatewaypin" ]]; then rm -f /usr/local/bin/gatewaypin; fi
print -r -- "installed. Administrative commands use sudo $PREFIX/boilerdown"
"$PREFIX/boilerdown" status
