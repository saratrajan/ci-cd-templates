#!/usr/bin/env bash
# Install the tools named in TOOLS under one cache folder, each at the version
# pinned in versions.env. Called by action.yml; it also runs on its own on any
# Linux x64 machine, and then writes env.sh in the cache folder to source.
#
#   TOOLS="ffmpeg chrome" bash install.sh install
#
# Commands: plan (which language runtimes are needed), key (cache key), install.
# Settings, all environment variables: TOOLS, CACHE_DIR, REQUIREMENTS,
# WHISPER_MODEL, WHISPER_REVISION, PYTHON_BIN.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=versions.env
source "$here/versions.env"

KNOWN="ffmpeg node python chrome whisper gh gcloud rclone elevenlabs"
CACHE=${CACHE_DIR:-$HOME/.cache/media-toolchain}
CACHE=${CACHE/#\~/$HOME}
PYTHON=${PYTHON_BIN:-python3}

mapfile -t tools < <(tr ', \t' '\n\n\n' <<< "${TOOLS:-}" | grep . | sort -u || true)

fail() {
  echo "::error::$*" >&2
  exit 1
}

has() {
  local tool
  for tool in "${tools[@]:-}"; do
    [ "$tool" = "$1" ] && return 0
  done
  return 1
}

needs_python() { has python || has whisper || has elevenlabs; }

output() {
  [ -n "${GITHUB_OUTPUT:-}" ] && echo "$1=$2" >> "$GITHUB_OUTPUT"
  echo "$1=$2"
}

add_path() {
  if [ -n "${GITHUB_PATH:-}" ]; then
    echo "$1" >> "$GITHUB_PATH"
  else
    printf 'export PATH=%q:"$PATH"\n' "$1" >> "$CACHE/env.sh"
  fi
  export PATH="$1:$PATH"
}

set_env() {
  if [ -n "${GITHUB_ENV:-}" ]; then
    echo "$1=$2" >> "$GITHUB_ENV"
  else
    printf 'export %s=%q\n' "$1" "$2" >> "$CACHE/env.sh"
  fi
  export "$1=$2"
}

whisper_model() { echo "${WHISPER_MODEL:-small.en}"; }

whisper_revision() {
  if [ -n "${WHISPER_REVISION:-}" ]; then
    echo "$WHISPER_REVISION"
    return
  fi
  case "$(whisper_model)" in
    tiny.en) echo "$WHISPER_REVISION_TINY_EN" ;;
    base.en) echo "$WHISPER_REVISION_BASE_EN" ;;
    small.en) echo "$WHISPER_REVISION_SMALL_EN" ;;
    *) echo "" ;;
  esac
}

check_inputs() {
  local tool
  for tool in "${tools[@]:-}"; do
    [ -z "$tool" ] && continue
    [[ " $KNOWN " == *" $tool "* ]] || fail "Unknown tool '$tool'. Known: $KNOWN"
  done
  if [ -n "${REQUIREMENTS:-}" ]; then
    has python || fail "A requirements file was given: add python to tools."
    [ -f "$REQUIREMENTS" ] || fail "No requirements file at $REQUIREMENTS"
  fi
  [[ "$(whisper_model)" =~ ^[A-Za-z0-9._/-]+$ ]] || fail "Odd whisper model name: $(whisper_model)"
}

# download URL ALGORITHM CHECKSUM FILE
download() {
  curl -fsSL --retry 3 --retry-delay 5 -o "$4" "$1"
  echo "$3  $4" | "${2}sum" -c --quiet - || fail "Checksum of $1 does not match the pin."
}

fetch_ffmpeg() {
  local name sum
  for name in ffmpeg ffprobe; do
    [ "$name" = ffmpeg ] && sum=$FFMPEG_SHA256 || sum=$FFPROBE_SHA256
    download "https://github.com/eugeneware/ffmpeg-static/releases/download/$FFMPEG_VERSION/$name-linux-x64.gz" \
      sha256 "$sum" "$1/$name.gz"
    gunzip "$1/$name.gz"
    chmod +x "$1/$name"
  done
}

fetch_chrome() {
  download "https://storage.googleapis.com/chrome-for-testing-public/$CHROME_VERSION/linux64/chrome-headless-shell-linux64.zip" \
    md5 "$CHROME_MD5" "$1/chrome.zip"
  unzip -q "$1/chrome.zip" -d "$1"
  rm "$1/chrome.zip"
}

fetch_gh() {
  download "https://github.com/cli/cli/releases/download/v$GH_VERSION/gh_${GH_VERSION}_linux_amd64.tar.gz" \
    sha256 "$GH_SHA256" "$1/gh.tar.gz"
  tar -xzf "$1/gh.tar.gz" -C "$1" --strip-components=1
  rm "$1/gh.tar.gz"
}

fetch_rclone() {
  download "https://github.com/rclone/rclone/releases/download/v$RCLONE_VERSION/rclone-v$RCLONE_VERSION-linux-amd64.zip" \
    sha256 "$RCLONE_SHA256" "$1/rclone.zip"
  unzip -q -j "$1/rclone.zip" "rclone-v$RCLONE_VERSION-linux-amd64/rclone" -d "$1"
  rm "$1/rclone.zip"
  chmod +x "$1/rclone"
}

fetch_gcloud() {
  download "https://dl.google.com/dl/cloudsdk/channels/rapid/downloads/google-cloud-cli-$GCLOUD_VERSION-linux-x86_64.tar.gz" \
    md5 "$GCLOUD_MD5" "$1/gcloud.tar.gz"
  tar -xzf "$1/gcloud.tar.gz" -C "$1"
  rm "$1/gcloud.tar.gz"
}

# install_once NAME VERSION: run fetch_NAME unless that version is complete.
# Sets TOOL_DIR.
install_once() {
  TOOL_DIR=$CACHE/tools/$1/$2
  if [ -f "$TOOL_DIR/.complete" ]; then
    echo "$1 $2: already installed"
    return
  fi
  echo "$1 $2: installing"
  local work
  work=$(mktemp -d "$CACHE/tmp.XXXXXX")
  "fetch_$1" "$work"
  rm -rf "$TOOL_DIR"
  mkdir -p "$(dirname "$TOOL_DIR")"
  mv "$work" "$TOOL_DIR"
  chmod 755 "$TOOL_DIR"
  touch "$TOOL_DIR/.complete"
}

install_venv() {
  local packages=() venv key
  has whisper && packages+=("faster-whisper==$FASTER_WHISPER_VERSION")
  has elevenlabs && packages+=("elevenlabs==$ELEVENLABS_VERSION")
  [ -n "${REQUIREMENTS:-}" ] && packages+=(-r "$REQUIREMENTS")

  key=$({
    "$PYTHON" -c 'import sys; print(sys.version, sys.executable)'
    echo "${packages[@]:-}"
    [ -n "${REQUIREMENTS:-}" ] && cat "$REQUIREMENTS"
    true
  } | sha256sum | cut -c1-16)
  venv=$CACHE/venvs/$key

  if [ -f "$venv/.complete" ] && "$venv/bin/python" -c '' 2> /dev/null; then
    echo "venv $key: already built"
  else
    echo "venv $key: building"
    rm -rf "$venv"
    "$PYTHON" -m venv "$venv"
    "$venv/bin/python" -m pip install --quiet --upgrade pip
    if [ ${#packages[@]} -gt 0 ]; then
      "$venv/bin/python" -m pip install --quiet "${packages[@]}"
    fi
    touch "$venv/.complete"
  fi

  add_path "$venv/bin"
  set_env VIRTUAL_ENV "$venv"
  output venv "$venv"
  output python "$venv/bin/python"
  output python-version "$("$venv/bin/python" -c 'import platform; print(platform.python_version())')"
  if has elevenlabs; then
    output elevenlabs-version "$ELEVENLABS_VERSION"
  fi
}

install_whisper() {
  local model revision dir
  model=$(whisper_model)
  revision=$(whisper_revision)
  dir=$CACHE/whisper/${model//\//--}-${revision:-main}
  if [ -f "$dir/.complete" ]; then
    echo "whisper $model: already downloaded"
  else
    echo "whisper $model: downloading"
    "$VIRTUAL_ENV/bin/python" - "$model" "$dir" "$revision" << 'PY'
import sys

from faster_whisper import download_model

download_model(sys.argv[1], output_dir=sys.argv[2], revision=sys.argv[3] or None)
PY
    touch "$dir/.complete"
  fi
  set_env WHISPER_MODEL_DIR "$dir"
  output whisper-model "$model"
  output whisper-model-dir "$dir"
}

install_tools() {
  [ "$(uname -sm)" = "Linux x86_64" ] || fail "Only Linux x64 is supported."
  mkdir -p "$CACHE"
  # Leftovers of an interrupted run; newer ones may belong to a run in progress.
  find "$CACHE" -maxdepth 1 -name 'tmp.*' -mmin +120 -exec rm -rf {} +
  [ -n "${GITHUB_ENV:-}" ] || : > "$CACHE/env.sh"
  output cache-dir "$CACHE"

  if has ffmpeg; then
    install_once ffmpeg "$FFMPEG_VERSION"
    add_path "$TOOL_DIR"
    output ffmpeg "$TOOL_DIR/ffmpeg"
    output ffprobe "$TOOL_DIR/ffprobe"
    output ffmpeg-version "$("$TOOL_DIR/ffmpeg" -version | awk 'NR == 1 { print $3 }')"
  fi

  if has node; then
    command -v node > /dev/null || fail "node is not installed (action.yml installs it with setup-node)."
    output node-version "$(node --version)"
  fi

  if has chrome; then
    local shell missing
    install_once chrome "$CHROME_VERSION"
    shell=$TOOL_DIR/chrome-headless-shell-linux64/chrome-headless-shell
    missing=$(ldd "$shell" | grep 'not found' || true)
    [ -z "$missing" ] || fail "Chrome needs system libraries (see runner/setup-ubuntu.sh): $missing"
    set_env CHROME_HEADLESS_SHELL "$shell"
    output chrome-path "$shell"
    output chrome-version "$CHROME_VERSION"
  fi

  if has gh; then
    install_once gh "$GH_VERSION"
    add_path "$TOOL_DIR/bin"
    output gh-version "$GH_VERSION"
  fi

  if has rclone; then
    install_once rclone "$RCLONE_VERSION"
    add_path "$TOOL_DIR"
    output rclone "$TOOL_DIR/rclone"
    output rclone-version "$RCLONE_VERSION"
  fi

  if has gcloud; then
    install_once gcloud "$GCLOUD_VERSION"
    add_path "$TOOL_DIR/google-cloud-sdk/bin"
    set_env CLOUDSDK_CORE_DISABLE_PROMPTS 1
    output gcloud-version "$GCLOUD_VERSION"
  fi

  if needs_python; then
    install_venv
  fi
  if has whisper; then
    install_whisper
  fi
}

case "${1:-install}" in
  plan)
    check_inputs
    if has node; then output node true; else output node false; fi
    if needs_python; then output python true; else output python false; fi
    output dir "$CACHE"
    ;;
  key)
    check_inputs
    output key "$({
      cat "$here/versions.env"
      printf '%s\n' "${tools[@]:-}" "$(whisper_model)" "$(whisper_revision)" "${PYTHON_VERSION:-}"
      [ -n "${REQUIREMENTS:-}" ] && cat "$REQUIREMENTS"
      true
    } | sha256sum | cut -c1-24)"
    ;;
  install)
    check_inputs
    install_tools
    ;;
  *)
    fail "Unknown command: $1"
    ;;
esac
