#!/usr/bin/env bash
# Turn an Ubuntu 24.04 machine into a self-hosted GitHub Actions runner that
# runs as a systemd service. Safe to run again: finished steps are skipped.
#
# Register a runner on private repositories only. On a public repository a
# pull request from a fork could run its code on your machine.
#
#   sudo ./setup-ubuntu.sh --url https://github.com/OWNER/PRIVATE-REPO --labels build
#
# The registration token (repository Settings, Actions, Runners, New runner) is
# asked for, or read from RUNNER_TOKEN. It is never an argument, so it does not
# land in the shell history.
set -euo pipefail

RUNNER_VERSION_PINNED=2.339.1
RUNNER_SHA256_PINNED=54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f

# Base packages only: what the runner itself, a headless browser and checks on its renders need.
# tesseract-ocr reads text off rendered frames (a media check can find text that should not be on screen).
PACKAGES=(
  ca-certificates curl git jq tar unzip xz-utils
  libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libcairo2 libcups2t64
  libdbus-1-3 libdrm2 libgbm1 libglib2.0-0t64 libnspr4 libnss3 libpango-1.0-0
  libx11-6 libxcb1 libxcomposite1 libxdamage1 libxext6 libxfixes3
  libxkbcommon0 libxrandr2 libatomic1 fonts-liberation fonts-noto-color-emoji
  tesseract-ocr
)

url=""
name=$(hostname)
labels=""
swap_size=auto
work_dir=""
runner_dir=/opt/actions-runner
runner_user=gha-runner
runner_version=$RUNNER_VERSION_PINNED
runner_sha256=""
replace=false
dry_run=false
register=true

usage() {
  cat << 'EOF'
Usage: sudo ./setup-ubuntu.sh --url URL [options]

  --url URL             the private repository to register on
  --name NAME           runner name (default: the host name)
  --labels a,b          extra labels
  --swap-size SIZE      like 4G; "auto" (default) makes 4G when RAM is under
                        8 GB; 0 makes none
  --work-dir DIR        job work folder (default: <runner-dir>/_work)
  --runner-dir DIR      where the runner is installed (default: /opt/actions-runner)
  --user NAME           account the service runs as (default: gha-runner)
  --runner-version V    another runner version; needs --runner-sha256
  --runner-sha256 SUM   checksum of that version's linux-x64 archive
  --replace             register again, replacing this machine's registration
  --no-register         do everything except register and start the service
  --dry-run             only say what would be done
EOF
}

die() {
  echo "Error: $*" >&2
  exit 1
}

say() { echo "==> $*"; }

# Run a command, or only print it in a dry run.
run() {
  if "$dry_run"; then
    echo "    would run: $*"
  else
    "$@"
  fi
}

# Run a command as the runner user, from the runner folder.
as_runner() {
  run runuser -u "$runner_user" -- env -C "$runner_dir" HOME="/home/$runner_user" "$@"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --url | --name | --labels | --swap-size | --work-dir | --runner-dir | --user | --runner-version | --runner-sha256)
      [ $# -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --url) url=$2 ;;
        --name) name=$2 ;;
        --labels) labels=$2 ;;
        --swap-size) swap_size=$2 ;;
        --work-dir) work_dir=$2 ;;
        --runner-dir) runner_dir=$2 ;;
        --user) runner_user=$2 ;;
        --runner-version) runner_version=$2 ;;
        --runner-sha256) runner_sha256=$2 ;;
      esac
      shift 2
      ;;
    --replace) replace=true && shift ;;
    --no-register) register=false && shift ;;
    --dry-run) dry_run=true && shift ;;
    -h | --help) usage && exit 0 ;;
    --token*) die "there is no token option: use the prompt or RUNNER_TOKEN" ;;
    *) usage >&2 && die "unknown option: $1" ;;
  esac
done

[[ "$url" =~ ^https://[^/]+/[^/]+(/[^/]+)?$ ]] || die "--url must look like https://github.com/OWNER/REPO"
[[ "$swap_size" =~ ^(auto|0|[0-9]+G)$ ]] || die "--swap-size must be auto, 0 or a size like 4G"
[[ "$runner_user" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "odd user name: $runner_user"
if [ "$runner_version" = "$RUNNER_VERSION_PINNED" ]; then
  runner_sha256=${runner_sha256:-$RUNNER_SHA256_PINNED}
fi
[ -n "$runner_sha256" ] || die "--runner-version needs --runner-sha256"
work_dir=${work_dir:-$runner_dir/_work}

if ! "$dry_run"; then
  [ "$(id -u)" -eq 0 ] || die "run with sudo"
  [ "$(uname -m)" = x86_64 ] || die "only x64 is supported"
fi
if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  system=$(. /etc/os-release && echo "${ID:-} ${VERSION_ID:-}")
  [ "$system" = "ubuntu 24.04" ] || echo "Warning: written for Ubuntu 24.04, this is $system" >&2
fi

install_packages() {
  local missing=() package
  for package in "${PACKAGES[@]}"; do
    dpkg-query -W -f='${Status}' "$package" 2> /dev/null | grep -q 'ok installed' || missing+=("$package")
  done
  if [ ${#missing[@]} -eq 0 ]; then
    say "Base packages: already installed"
    return
  fi
  say "Installing base packages: ${missing[*]}"
  run apt-get update -qq
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${missing[@]}"
}

make_swap() {
  local size=$swap_size ram_kb swap_kb
  if [ "$size" = auto ]; then
    ram_kb=$(awk '/^MemTotal/ { print $2 }' /proc/meminfo)
    [ "$ram_kb" -lt $((8 * 1024 * 1024)) ] && size=4G || size=0
  fi
  if [ "$size" = 0 ]; then
    say "Swap file: not needed"
    return
  fi
  swap_kb=$(awk '/^SwapTotal/ { print $2 }' /proc/meminfo)
  # A swap area reports slightly less than its file size.
  if [ "$swap_kb" -ge $(((${size%G} * 1024 - 8) * 1024)) ]; then
    say "Swap: already $((swap_kb / 1024)) MB"
    return
  fi
  if [ -e /swapfile ]; then
    say "Swap: /swapfile exists, so it is left as it is (now $((swap_kb / 1024)) MB of swap)"
    return
  fi
  say "Creating a $size swap file at /swapfile"
  run fallocate -l "$size" /swapfile
  run chmod 600 /swapfile
  run mkswap /swapfile
  run swapon /swapfile
  if ! grep -q '^/swapfile ' /etc/fstab; then
    run sh -c 'echo "/swapfile none swap sw 0 0" >> /etc/fstab'
  fi
}

make_user_and_folders() {
  if id "$runner_user" > /dev/null 2>&1; then
    say "User $runner_user: exists"
  else
    say "Creating the user $runner_user"
    run useradd --create-home --shell /bin/bash "$runner_user"
  fi
  # actions/setup-python expects /opt/hostedtoolcache on Linux.
  say "Folders: $runner_dir, $work_dir, /opt/hostedtoolcache"
  run install -d -o "$runner_user" -g "$runner_user" "$runner_dir" "$work_dir" /opt/hostedtoolcache
}

install_runner() {
  if [ -x "$runner_dir/config.sh" ]; then
    say "Runner: already unpacked in $runner_dir (it updates itself)"
    return
  fi
  say "Downloading the runner $runner_version"
  if "$dry_run"; then
    echo "    would download, check and unpack it into $runner_dir, then install its dependencies"
    return
  fi
  local archive
  archive=$(mktemp)
  curl -fsSL --retry 3 -o "$archive" \
    "https://github.com/actions/runner/releases/download/v$runner_version/actions-runner-linux-x64-$runner_version.tar.gz"
  echo "$runner_sha256  $archive" | sha256sum -c --quiet - || die "the runner archive does not match its checksum"
  chmod 644 "$archive"
  as_runner tar -xzf "$archive"
  rm -f "$archive"
  say "Installing what the runner itself needs"
  "$runner_dir/bin/installdependencies.sh"
}

register_runner() {
  if [ -f "$runner_dir/.runner" ] && ! "$replace"; then
    say "Registration: already registered (use --replace to register again)"
    return
  fi
  say "Registering $name on $url"
  if "$dry_run"; then
    echo "    would ask for the token and run config.sh"
    return
  fi
  local token=${RUNNER_TOKEN:-}
  if [ -z "$token" ]; then
    read -r -s -p "Registration token: " token < /dev/tty
    echo
  fi
  [ -n "$token" ] || die "no registration token"
  if [ -f "$runner_dir/.runner" ]; then
    if [ -f "$runner_dir/.service" ]; then
      (cd "$runner_dir" && ./svc.sh stop && ./svc.sh uninstall)
    fi
    rm -f "$runner_dir/.runner" "$runner_dir/.credentials" "$runner_dir/.credentials_rsaparams"
  fi
  local options=(--unattended --url "$url" --name "$name" --work "$work_dir" --replace)
  [ -n "$labels" ] && options+=(--labels "$labels")
  # The runner reads the token from this variable, so it is not on a command line.
  ACTIONS_RUNNER_INPUT_TOKEN=$token runuser -u "$runner_user" -- \
    env -C "$runner_dir" HOME="/home/$runner_user" ./config.sh "${options[@]}"
}

start_service() {
  if "$dry_run"; then
    say "Service"
    echo "    would install and start the systemd service for $runner_user"
    return
  fi
  cd "$runner_dir"
  if [ -f .service ]; then
    say "Service: already installed"
  else
    say "Installing the service"
    ./svc.sh install "$runner_user"
  fi
  say "Starting the service"
  ./svc.sh start
  ./svc.sh status | head -n 5 || true
}

install_packages
make_swap
make_user_and_folders
install_runner

if ! "$register"; then
  say "Stopped before registration (--no-register). Nothing is registered or running."
  exit 0
fi
register_runner
start_service
if "$dry_run"; then
  say "Dry run: nothing was changed."
  exit 0
fi
say "Done. $name is registered on $url with the labels self-hosted, linux, x64${labels:+, $labels}."
