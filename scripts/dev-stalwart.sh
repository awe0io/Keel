#!/usr/bin/env bash
# Runs a throwaway Stalwart for tests and fixture capture.
#
#   scripts/dev-stalwart.sh start   download (once), wipe the data, start
#   scripts/dev-stalwart.sh stop
#   scripts/dev-stalwart.sh url     print the base URL
#
# The server runs in recovery mode: one plain-HTTP port on 127.0.0.1 with a
# full JMAP endpoint, OAuth metadata and dynamic client registration, and an
# admin account (admin / keel-dev-pass). No SMTP, so nothing leaves the box.
# It never touches any other Stalwart on the machine: its own port, its own
# data directory, its own pid file.
set -euo pipefail

VERSION="${KEEL_STALWART_VERSION:-v1.2.4}"
PORT="${KEEL_STALWART_PORT:-18890}"
ADMIN="${KEEL_STALWART_ADMIN:-admin:keel-dev-pass}"
ROOT="${KEEL_STALWART_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/keel-stalwart}"
BASE_URL="http://127.0.0.1:$PORT"
PID_FILE="$ROOT/stalwart.pid"

target() {
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) echo aarch64-apple-darwin ;;
    Darwin-x86_64) echo x86_64-apple-darwin ;;
    Linux-aarch64 | Linux-arm64) echo aarch64-unknown-linux-gnu ;;
    Linux-x86_64) echo x86_64-unknown-linux-gnu ;;
    *) echo "Unsupported platform: $(uname -s)-$(uname -m)" >&2; exit 1 ;;
  esac
}

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

install_binary() {
  local name bin_dir url tmp expected actual
  name="stalwart-$(target).tar.gz"
  bin_dir="$ROOT/bin/$VERSION"
  [[ -x "$bin_dir/stalwart" ]] && return
  mkdir -p "$bin_dir"
  url="https://github.com/stalwartlabs/stalwart/releases/download/$VERSION/$name"
  tmp="$(mktemp -d)"
  echo "Downloading Stalwart $VERSION ($(target))" >&2
  curl -fsSL --retry 3 -o "$tmp/$name" "$url"
  curl -fsSL --retry 3 -o "$tmp/$name.sha256" "$url.sha256"
  expected="$(cut -d' ' -f1 < "$tmp/$name.sha256")"
  actual="$(sha256 "$tmp/$name")"
  if [[ "$expected" != "$actual" ]]; then
    echo "Checksum mismatch for $name: expected $expected, got $actual" >&2
    exit 1
  fi
  tar xzf "$tmp/$name" -C "$bin_dir"
  chmod +x "$bin_dir/stalwart"
  rm -rf "$tmp"
}

stop() {
  if [[ -f "$PID_FILE" ]]; then
    local pid
    pid="$(cat "$PID_FILE")"
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid"
      for _ in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    fi
    rm -f "$PID_FILE"
  fi
}

start() {
  install_binary
  stop
  rm -rf "$ROOT/data"
  mkdir -p "$ROOT/data"
  printf '{"@type":"RocksDb","path":"%s"}\n' "$ROOT/data" > "$ROOT/config.json"
  STALWART_RECOVERY_MODE=true \
  STALWART_RECOVERY_MODE_PORT="$PORT" \
  STALWART_RECOVERY_MODE_BIND=127.0.0.1 \
  STALWART_RECOVERY_ADMIN="$ADMIN" \
    nohup "$ROOT/bin/$VERSION/stalwart" -c "$ROOT/config.json" > "$ROOT/stalwart.log" 2>&1 &
  echo $! > "$PID_FILE"
  for _ in $(seq 1 100); do
    if curl -fsS -o /dev/null -u "$ADMIN" "$BASE_URL/jmap/session" 2>/dev/null; then
      echo "Stalwart $VERSION is up at $BASE_URL (log: $ROOT/stalwart.log)" >&2
      return
    fi
    sleep 0.2
  done
  echo "Stalwart did not come up. Log:" >&2
  cat "$ROOT/stalwart.log" >&2
  exit 1
}

case "${1:-}" in
  start) start ;;
  stop) stop ;;
  url) echo "$BASE_URL" ;;
  *) echo "usage: $0 start|stop|url" >&2; exit 2 ;;
esac
