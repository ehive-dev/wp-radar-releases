#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# BEGIN eHive APT index recovery
# Standalone installer. Only repair confirmed, damaged local APT indexes.
ehive_refresh_indexes() {
  command -v python3 >/dev/null || { echo "APT-Reparatur benötigt Python 3." >&2; return 1; }
  python3 -I -S - <<'PY_APT_INDEX' >&2
import fcntl, lzma, os, subprocess, sys, tempfile
from pathlib import Path

lists = Path("/var/lib/apt/lists")
def stop(message):
    sys.exit("APT-Reparatur abgebrochen: " + message)

def lock_lists():
    # APT uses POSIX record locks. Never delete or replace its lock file.
    fd = os.open(lists / "lock", os.O_RDWR | os.O_NOFOLLOW)
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        stop("Paketlisten sind gesperrt.")
    return os.fdopen(fd, "r+")

def corrupt(path):
    try:
        with lzma.open(path) as stream:
            while stream.read(256 * 1024):
                pass
    except (EOFError, lzma.LZMAError):
        return True
    return False

def repair():
    config = subprocess.check_output(["apt-config", "shell", "L", "Dir::State::lists/d"], text=True)
    if config.strip() not in ("L='%s/'" % lists, "L='%s'" % lists) or lists.resolve() != lists:
        stop("abweichendes APT-Verzeichnis.")
    with lock_lists():
        fs = os.statvfs(lists)
        if fs.f_flag & os.ST_RDONLY or fs.f_favail == 0:
            stop("Dateisystem schreibgeschützt oder keine freien Inodes.")
        if fs.f_bavail * fs.f_frsize < 64 * 1024**2:
            stop("weniger als 64 MiB frei.")
        dev = lists.stat().st_dev
        disk = Path("/sys/dev/block/%s:%s" % (os.major(dev), os.minor(dev))).resolve()
        errors = Path("/sys/fs/ext4") / disk.name / "errors_count"
        if errors.exists() and errors.read_text().strip() != "0":
            stop("ext4 meldet Dateisystemfehler.")
        bad = [p for p in lists.iterdir() if p.suffix in (".xz", ".lzma")
               and not p.is_symlink() and p.is_file() and corrupt(p)]
        if not bad:
            stop("keine defekte XZ/LZMA-Paketliste gefunden.")
        backup = Path(tempfile.mkdtemp(prefix="ehive-lists-", dir=lists.parent))
        print("Sichere defekte APT-Listen in", backup, flush=True)
        try:
            for p in bad:
                p.rename(backup / p.name)
        except OSError:
            for old in backup.iterdir():
                old.rename(lists / old.name)
            backup.rmdir()
            raise
    # Release the POSIX lock before APT downloads and verifies new indexes.
    try:
        subprocess.run(["apt-get", "--error-on=any", "update"], check=True, stdin=subprocess.DEVNULL)
    finally:
        with lock_lists():
            complete = True
            for old in backup.iterdir():
                new = lists / old.name
                if not os.path.lexists(new):
                    old.rename(new)
                    complete = False
                elif new.is_file() and not new.is_symlink() and not corrupt(new):
                    old.unlink()
                else:
                    complete = False
            if not any(backup.iterdir()):
                backup.rmdir()
    if not complete:
        stop("Paketlisten konnten nicht vollständig ersetzt werden.")
    print("APT-Paketlisten erfolgreich erneuert und geprüft.")

try:
    repair()
except (OSError, subprocess.CalledProcessError) as error:
    stop(str(error))
PY_APT_INDEX
}

ehive_index_retry=0
ehive_apt_get() {
  local error_log rc
  if [[ " $* " == *" install "* && " $* " != *" --no-remove "* ]]; then set -- --no-remove "$@"; fi
  error_log=$(mktemp /tmp/ehive-apt.XXXXXXXX) || return 1
  # Keep stdout separate and show stderr live, including any dpkg prompts.
  if { apt-get "$@" 2>&1 >&3 | tee "$error_log" >&2; } 3>&1; then
    rc=0
  else
    rc=$?
  fi
  if (( rc == 100 && ehive_index_retry == 0 )) &&
     grep -Eq '^E: lzma_read:.*\((9|10)\)' "$error_log" &&
     ! grep -Eiq 'I/O error|Input/output error|Read-only file system|No space left|Eingabe-/Ausgabefehler|Kein Speicherplatz|schreibgeschützt' "$error_log"; then
    ehive_index_retry=1
    rm -f -- "$error_log"
    echo "APT-Lesefehler. Prüfe komprimierte Paketlisten ..." >&2
    ehive_refresh_indexes || return "$rc"
    # The strict refresh already completed an update. Retry other operations once.
    if [[ " $* " == *" update "* ]]; then return 0; fi
    apt-get "$@"
  else
    rm -f -- "$error_log"
    return "$rc"
  fi
}
# END eHive APT index recovery

APP_NAME='wp-radar'
REPO='ehive-dev/wp-radar-releases'
UNIT="${APP_NAME}.service"
HEALTH_URL='http://127.0.0.1:3012/api/health'
TAG=''
while (( $# )); do
  case "$1" in --tag) TAG="${2:?Tag fehlt}"; shift 2;; *) echo "Unbekanntes Argument: $1" >&2; exit 2;; esac
done
[[ "$(id -u)" == 0 ]] || { echo 'Bitte als root ausführen.' >&2; exit 1; }
for tool in curl jq dpkg dpkg-deb sha256sum systemctl apt-get; do command -v "$tool" >/dev/null || { echo "Werkzeug fehlt: $tool" >&2; exit 1; }; done
[[ "$(dpkg --print-architecture)" == arm64 ]] || { echo 'Dieses Paket benötigt arm64.' >&2; exit 1; }
work="$(mktemp -d -t ehive-app-install.XXXXXX)"
finish(){ local rc=$?; trap - EXIT; rm -rf -- "$work"; exit "$rc"; }
trap finish EXIT
fetch(){ curl -fsSL --connect-timeout 10 --max-time 300 --retry 2 "$@"; }
if [[ -n "$TAG" ]]; then
  [[ "$TAG" =~ ^[A-Za-z0-9._-]+$ ]] || { echo 'Ungültiger Tag.' >&2; exit 1; }
  release="$(fetch "https://api.github.com/repos/$REPO/releases/tags/$TAG")"
else
  # These preview applications may not have a stable release yet.
  release="$(fetch "https://api.github.com/repos/$REPO/releases?per_page=30" | jq -ce '[.[] | select(.draft == false)] | ([.[] | select(.prerelease == false)][0] // .[0]) | select(. != null)')"
fi
[[ "$(jq -r '.draft' <<<"$release")" == false ]] || { echo 'Entwürfe werden nicht installiert.' >&2; exit 1; }
tag="$(jq -er '.tag_name' <<<"$release")"
version="${tag#v}"
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*(-rc\.[0-9]+)?$ ]] || { echo 'Nicht unterstützte Paketversion.' >&2; exit 1; }
deb_version="${version/-rc./~rc}"
asset="${APP_NAME}_${version}_arm64.deb"
asset_url="$(jq -er --arg name "$asset" '.assets[] | select(.name == $name) | .browser_download_url' <<<"$release")"
sums_url="$(jq -er '.assets[] | select(.name == "SHA256SUMS") | .browser_download_url' <<<"$release")"
echo "Lade $APP_NAME $tag (prerelease=$(jq -r '.prerelease' <<<"$release")) ..."
fetch "$asset_url" -o "$work/$asset"
fetch "$sums_url" -o "$work/SHA256SUMS"
expected="$(awk -v name="$asset" '$2 == name {print $1}' "$work/SHA256SUMS")"
[[ "$expected" =~ ^[a-f0-9]{64}$ ]] || { echo 'Paketprüfsumme fehlt oder ist mehrdeutig.' >&2; exit 1; }
actual="$(sha256sum "$work/$asset")"; actual="${actual%% *}"
[[ "$actual" == "$expected" ]] || { echo 'Paketprüfsumme stimmt nicht.' >&2; exit 1; }
[[ "$(dpkg-deb -f "$work/$asset" Package)" == "$APP_NAME" && "$(dpkg-deb -f "$work/$asset" Version)" == "$deb_version" && "$(dpkg-deb -f "$work/$asset" Architecture)" == arm64 ]] || { echo 'Paket passt nicht zu Name, Version oder Architektur.' >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
echo "Installiere $APP_NAME $version ..."
# Allow apt's unprivileged download user to read this public, verified package.
chmod 0755 "$work"
chmod 0644 "$work/$asset"
ehive_apt_get -o DPkg::Lock::Timeout=120 update
ehive_apt_get -o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold --fix-broken --no-remove --no-install-recommends -y install "$work/$asset"
systemctl daemon-reload
systemctl enable --now "$UNIT"
systemctl restart "$UNIT"
for (( attempt=0; attempt<40; attempt++ )); do
  if curl --max-time 5 -fsS "$HEALTH_URL" >/dev/null; then echo "Installiert: $APP_NAME $version (healthy @ $HEALTH_URL)"; exit 0; fi
  sleep 1
done
echo "Healthcheck für $APP_NAME fehlgeschlagen." >&2
exit 1
