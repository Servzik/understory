#!/usr/bin/env bash
# Check that this computer can run the labs, and say which groups of labs it is ready for.
# Read-only: it installs and changes nothing. Works with bash 3.2 (macOS) and later.
#
#   bash tools/doctor.sh          exit code 0 if the Docker labs can run, 1 if not
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ -d "$HERE/.bin" ] && PATH="$HERE/.bin:$PATH"
problems=0; missing_kube=""; missing_sc=""
good() { printf '  ok       %-10s %s\n' "$1" "$2"; }
note() { printf '  note     %-10s %s\n' "$1" "$2"; }
miss() { printf '  missing  %-10s %s\n' "$1" "$2"; }
have() { command -v "$1" >/dev/null 2>&1; }
first() { head -n 1 | tr -d '\r' | cut -c 1-70; }

echo "Needed by every lab"
case "$(uname -s)" in
  Linux)
    if grep -qi microsoft /proc/version 2>/dev/null; then good system "WSL2"
      case "$HERE" in /mnt/[a-z]/*) note folder "clone inside WSL (for example ~/understory), not under /mnt: file access there is much slower" ;; esac
    else good system "Linux"; fi ;;
  Darwin) note system "macOS: the labs have not been run here; see the setup guide" ;;
  MINGW*|MSYS*) good system "Windows with Git Bash" ;;
  *) note system "$(uname -s): not tested" ;;
esac
if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then good bash "$BASH_VERSION"; else miss bash "$BASH_VERSION is too old: some labs need 4 or later"; problems=1; fi
if timeout 1 true >/dev/null 2>&1 && date +%s%N | grep -q '^[0-9]*$'; then good coreutils "GNU"; else miss coreutils "the labs use GNU timeout, date and sed (macOS: brew install coreutils gnu-sed grep)"; problems=1; fi
for t in git curl; do if have $t; then good $t "$($t --version | first)"; else miss $t "install it with your package manager"; problems=1; fi; done
py=""; for p in "$HERE/.venv/bin/python" "$HERE/.venv/Scripts/python.exe" python3 python; do
  "$p" -c 'import sys; sys.exit(sys.version_info < (3, 10))' >/dev/null 2>&1 && { py=$p; break; }; done
if [ -n "$py" ]; then good python "$("$py" --version 2>&1 | first)"; else miss python "Python 3.10 or later"; problems=1; fi
if ! have docker; then miss docker "Docker Desktop or Docker Engine"; problems=1
elif ! info=$(docker info --format '{{.ServerVersion}}|{{.NCPU}}|{{.MemTotal}}|{{.OSType}}|{{.Architecture}}|{{.Driver}}' 2>/dev/null) || [ -z "$info" ]; then
  miss docker "installed, but not reachable: start Docker, or check that your user may use it"; problems=1
else
  IFS='|' read -r ver cpus mem ostype arch driver <<< "$(printf '%s' "$info" | tr -d '\r')"
  gb=$(( mem / 1000000000 ))
  good docker "$ver, $cpus CPUs, $gb GB of memory"
  [ "$ostype" = linux ] || { miss docker "it is in $ostype container mode; switch to Linux containers"; problems=1; }
  [ "$gb" -ge 8 ] || note memory "$gb GB: the single-container labs fit; the larger cluster labs want 8 GB or more"
  case "$arch" in x86_64|amd64) ;; *) note cpu "$arch: the labs were only run on x86-64, and a few images and downloads are x86-64 only" ;; esac
  [ "$driver" = overlayfs ] || note storage "driver $driver: lab C1 expects Docker's containerd image store"
fi

echo "Kubernetes labs"
for t in kind kubectl helm; do
  if have $t; then
    case $t in kind) v=$(kind version 2>/dev/null | first) ;; kubectl) v=$(kubectl version --client 2>/dev/null | first) ;; helm) v=$(helm version --short 2>/dev/null | first) ;; esac
    good $t "$v"
  else miss $t ""; missing_kube="$missing_kube $t"; fi
done
if [ -r /proc/sys/fs/inotify/max_user_instances ] && [ "$(cat /proc/sys/fs/inotify/max_user_instances)" -lt 512 ]; then
  note inotify "max_user_instances is $(cat /proc/sys/fs/inotify/max_user_instances); clusters with several nodes want 512 (see the setup guide)"
fi

echo "Supply-chain labs (Part F) and the coding lab"
for t in go openssl syft grype cosign crane kyverno; do
  if have $t; then good $t ""; else miss $t ""; missing_sc="$missing_sc $t"; fi
done
if [ -n "$py" ] && "$py" -c 'import checkov' >/dev/null 2>&1; then good checkov ""; else miss checkov "make venv-labs"; missing_sc="$missing_sc checkov"; fi

echo "GPU labs (Part H)"
if have nvidia-smi; then good gpu "$(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader 2>/dev/null | first)"
else note gpu "no NVIDIA driver found; H19, H20, H21 and the KWOK labs still run on a CPU"; fi

echo
if [ $problems -ne 0 ]; then echo "Not ready: fix the items marked missing in the first group."; echo "Guide: docs/00-start-here/setup.md"; exit 1; fi
echo "Ready for the Docker labs."
if [ -z "$missing_kube" ]; then echo "Ready for the Kubernetes labs."; else echo "Kubernetes labs: install$missing_kube"; fi
if [ -z "$missing_sc" ]; then echo "Ready for the supply-chain and coding labs."; else echo "Supply-chain and coding labs: install$missing_sc"; fi
