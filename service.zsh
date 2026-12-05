# Shared by the installer and the privileged management commands.
trusted_path() {
  local item=${1:a} mode permissions
  while [[ $item != / ]]; do
    if [[ -L $item || ! -O $item ]] || ! mode=$(stat -f %Lp "$item") ||
        (( (8#$mode & 8#22) != 0 )); then
      print -u2 -r -- "boilerdown: unsafe ownership or permissions on $item"
      return 1
    fi
    permissions=$(ls -lde "$item") || return 1
    if print -r -- "$permissions" | awk '/ allow / && /write|append|add_file|add_subdirectory|delete|chown/ {found=1} END{exit !found}'; then
      print -u2 -r -- "boilerdown: write access granted by an ACL on $item"
      return 1
    fi
    item=${item:h}
  done
}

lock_installation() {
  local lock=/usr/local/.boilerdown.lock
  if [[ -e $lock || -L $lock ]]; then trusted_path "$lock" || return 1; fi
  : >> "$lock" || return 1
  zmodload zsh/system || return 1
  typeset -g lifecycle_fd
  zsystem flock -t 0 -f lifecycle_fd "$lock" || { print -u2 'another boilerdown installation change is running'; return 1; }
}

stop_service() {
  local target=system/$1 info pid i rc
  if info=$(launchctl print "$target" 2>&1); then :
  else
    rc=$?
    if [[ $rc == 113 || $info == *'Could not find service'* ]]; then return 0; fi
    print -u2 -r -- "$info"
    return 1
  fi
  pid=$(print -r -- "$info" | awk '$1=="pid" && $3~/^[0-9]+$/ {print $3;exit}')
  launchctl bootout "$target" || return 1
  for i in {1..40}; do
    if ! launchctl print "$target" >/dev/null 2>&1 &&
        { [[ -z $pid ]] || ! kill -0 "$pid" 2>/dev/null; }; then return 0; fi
    sleep 0.25
  done
  print -u2 -r -- "boilerdown: timed out stopping $target"
  return 1
}
