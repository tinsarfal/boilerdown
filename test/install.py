"""Exercise the macOS installer and uninstaller in an ordinary user's temporary directory."""
import os
from pathlib import Path
import subprocess
import tempfile

PROJECT = Path(__file__).resolve().parents[1]
SYSTEM_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"


def write_executable(path, body):
    path.write_text(body)
    path.chmod(0o755)


def main():
    if os.geteuid() == 0:
        raise SystemExit("Run the installation fixtures as an ordinary user.")
    with tempfile.TemporaryDirectory(prefix="boilerdown-install-test-") as temp:
        root = Path(temp).resolve()
        src = root / "source"
        mock = root / "mock"
        prefix = root / "usr/local/boilerdown"
        logs = root / "Library/Logs/boilerdown"
        plists = root / "Library/LaunchDaemons"
        jobs = root / "jobs"
        for directory in (src, mock, prefix.parent / "bin", logs.parent, plists, jobs):
            directory.mkdir(parents=True)
        env = dict(os.environ, FIXTURE=str(root), BOILERDOWN_PREFIX=str(root / "unrelated"))
        (root / "unrelated").mkdir()
        (root / "unrelated/keep").touch()

        # Relocate absolute install paths in test copies only. Use real file operations,
        # flock, Clang and plutil. Simulate root ownership with the fixture owner's UID.
        for name in ("install.sh", "service.zsh", "boilerdown", "boilerdownd", "config.default", "gwprobe.c"):
            data = (PROJECT / name).read_text()
            if name not in ("gwprobe.c", "config.default"):
                data = data.replace("/usr/local", str(root / "usr/local")).replace("/Library/", str(root / "Library") + "/")
                data = data.replace("(( EUID == 0 ))", "(( 1 ))").replace("-o root -g wheel ", "")
                data = data.replace("while [[ $item != / ]];", 'while [[ $item != "$FIXTURE" ]];')
                data = data.replace("PATH=" + SYSTEM_PATH, "PATH=" + str(mock) + ":" + SYSTEM_PATH)
            (src / name).write_text(data)
            (src / name).chmod((PROJECT / name).stat().st_mode & 0o777)

        write_executable(mock / "clang", """#!/bin/sh
[ ! -f "$FIXTURE/fail-build" ] || exit 1
exec /usr/bin/clang "$@"
""")
        write_executable(mock / "sleep", "#!/bin/sh\nexit 0\n")
        write_executable(mock / "rm", """#!/bin/sh
for item do
    if [ -f "$FIXTURE/keep-legacy-plist" ] && [ "$item" = "$FIXTURE/Library/LaunchDaemons/local.gatewaypin.plist" ]; then exit 1; fi
done
exec /bin/rm "$@"
""")
        write_executable(mock / "launchctl", """#!/bin/zsh -f
print -r -- "$*" >> "$FIXTURE/launch.log"
case $1 in
  print) job=$FIXTURE/jobs/${2:t}; [[ -e $job ]] || exit 113; print "pid = $(<$job)" ;;
  bootout)
    [[ ! -e $FIXTURE/fail-stop ]] || exit 1
    rm "$FIXTURE/jobs/${2:t}" || exit 1
    if [[ -f $FIXTURE/interrupted ]]; then rm "$FIXTURE/interrupted"; exit 1; fi ;;
  bootstrap)
    label=${3:t:r}
    [[ -f $3 ]] || exit 1
    pid=90000001
    if [[ -f $FIXTURE/nextpid ]]; then pid=$(( $(<"$FIXTURE/nextpid") + 1 )); fi
    print "$pid" > "$FIXTURE/nextpid"
    print "$pid" > "$FIXTURE/jobs/$label"
    if [[ -f $FIXTURE/no-heartbeat ]]; then rm "$FIXTURE/no-heartbeat"; exit 0; fi
    if [[ $label == local.boilerdown ]]; then
      print -r -- "pid=$pid" > "$FIXTURE/Library/Logs/boilerdown/state"
      print -r -- "lifecycle=running" >> "$FIXTURE/Library/Logs/boilerdown/state"
      print -r -- "updated=$(date +%s)" >> "$FIXTURE/Library/Logs/boilerdown/state"
    fi ;;
  *) exit 2 ;;
esac
""")
        for name in ("arp", "ndp", "route", "nc"):
            write_executable(mock / name, '#!/bin/sh\ntouch "$FIXTURE/unexpected-network-call"\nexit 1\n')

        def run(command, *args, succeeds=True):
            result = subprocess.run([str(command), *args], env=env, cwd=src, text=True,
                                    capture_output=True, timeout=90)
            assert (result.returncode == 0) == succeeds, (command.name, result.returncode, result.stdout, result.stderr)
            return result.stdout + result.stderr

        installer = src / "install.sh"
        run(installer)
        cli = prefix / "boilerdown"
        assert (jobs / "local.boilerdown").exists() and (plists / "local.boilerdown.plist").exists()
        assert (prefix.parent / "bin/boilerdown").resolve() == cli
        (prefix / "config").write_text("PIN_ANY=1\n")
        (prefix / "local-notes").write_text("keep this\n")
        (logs / "events.tsv").write_text("42\t1970-01-01 00:00:42\tIPv4\ten0\t192.0.2.1\t3.0\toutage\t0/2\n")
        cli.write_text(cli.read_text() + "\n# previous release\n")
        before = cli.read_bytes()
        (root / "fail-build").touch()
        last_log = (root / "launch.log").read_bytes()
        run(installer, succeeds=False)
        assert cli.read_bytes() == before and (root / "launch.log").read_bytes() == last_log
        (root / "fail-build").unlink()

        (prefix / "config").write_text("PROBE_MS=0\n")
        run(installer, succeeds=False)
        assert (root / "launch.log").read_bytes() == last_log
        (prefix / "config").write_text("PIN_ANY=1\n")
        (root / "interrupted").touch()
        run(installer, succeeds=False)
        assert cli.read_bytes() == before and (jobs / "local.boilerdown").exists()
        (root / "no-heartbeat").touch()
        assert "restoring" in run(installer, succeeds=False)
        assert cli.read_bytes() == before and (jobs / "local.boilerdown").exists()
        run(installer)
        assert cli.read_bytes() != before and (prefix / "config").read_text() == "PIN_ANY=1\n"
        shortcut = prefix.parent / "bin/boilerdown"
        shortcut.parent.chmod(0o777)
        run(shortcut, "pause", succeeds=False)
        assert not (prefix / "paused").exists()
        run(cli, "pause")
        assert (prefix / "paused").exists()
        run(cli, "resume")
        assert not (prefix / "paused").exists()

        (root / "fail-stop").touch()
        run(cli, "uninstall", succeeds=False)
        assert cli.exists() and (plists / "local.boilerdown.plist").exists()
        (root / "fail-stop").unlink()
        run(cli, "uninstall")
        assert not cli.exists() and not (jobs / "local.boilerdown").exists()
        assert (prefix / "local-notes").exists() and (root / "unrelated/keep").exists()
        assert (logs / "events.tsv").read_text().startswith("42\t")

        # Migration must also restore the original job and log directory if readiness fails.
        old = prefix.parent / "gatewaypin"
        old.mkdir()
        (old / "config").write_text("THRESHOLD=4\n")
        oldlogs = logs.with_name("gatewaypin")
        logs.rename(oldlogs)
        (plists / "local.gatewaypin.plist").touch()
        (jobs / "local.gatewaypin").write_text("90000000\n")
        (root / "no-heartbeat").touch()
        run(installer, succeeds=False)
        assert (jobs / "local.gatewaypin").exists() and (oldlogs / "events.tsv").exists()
        (root / "keep-legacy-plist").touch()
        run(installer, succeeds=False)
        assert (jobs / "local.gatewaypin").exists() and not (jobs / "local.boilerdown").exists()
        assert (oldlogs / "events.tsv").exists()
        (root / "keep-legacy-plist").unlink()
        run(installer)
        assert not (jobs / "local.gatewaypin").exists()
        assert (logs / "events.tsv").exists() and (prefix / "config").read_text() == "THRESHOLD=4\n"
        assert not (root / "unexpected-network-call").exists()
        print("Install, upgrade preflight, rollback, legacy migration, controls and uninstall passed.")


if __name__ == "__main__":
    main()
