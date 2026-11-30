#!/usr/bin/env bash
# Runs an x86_64 `bb` binary on an emulated CPU without AVX and fails when it
# dies by a signal.
#
# `qemu64` is the CPU model a QEMU/KVM guest gets by default, so it is what a
# virtual machine or CI agent often runs on. The Rust code targets plain x86-64,
# but the binary also carries C code (ring, and the dbus and OpenSSL that the
# keyring backend vendors). A C compiler that emits AVX for it produces a binary
# that starts, prints its version and then dies with SIGILL on the first command
# that reaches that code. The three calls below reach each part.
#
# Usage: baseline-cpu-smoke.sh <path to bb>
# Needs: qemu-x86_64 (qemu-user), openssl.
set -euo pipefail

bb=$(realpath "$1")
cpu=qemu64
work=$(mktemp -d)
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

export HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config"
export NO_COLOR=1 BB_NO_UPDATE_CHECK=1 BB_SKILL_NO_AUTO_REFRESH=1
mkdir -p "$XDG_CONFIG_HOME"
unset BB_EMAIL BB_TOKEN BB_KEYRING_DISABLE BB_API_BASE BB_REPO

failed=0

# Runs bb on the emulated CPU. An exit code above 128 is a death by signal; any
# other code is bb answering, which is all this check asks for.
check() {
  local name=$1
  shift
  local code=0
  qemu-x86_64 -cpu "$cpu" "$bb" "$@" >"$work/out" 2>&1 || code=$?
  if [ "$code" -gt 128 ]; then
    echo "FAIL  $name: killed by signal $((code - 128))"
    failed=1
  else
    echo "ok    $name: exit $code"
  fi
  sed 's/^/        /' "$work/out" | head -5
}

check "starts" --version

# No credentials in the environment, so bb asks the keyring: dbus and OpenSSL.
check "keyring lookup" auth status --json

# A TLS handshake, so ring picks its implementation for this CPU. The server is
# local and its certificate is self-signed: the request fails, after the code
# under test has run.
port=18443
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=localhost" \
  -keyout "$work/key.pem" -out "$work/cert.pem" >/dev/null 2>&1
openssl s_server -accept "127.0.0.1:$port" -cert "$work/cert.pem" -key "$work/key.pem" \
  -www -state >"$work/server.log" 2>&1 &
server_pid=$!
for _ in $(seq 1 50); do
  if grep -q "ACCEPT" "$work/server.log" 2>/dev/null; then break; fi
  sleep 0.1
done

BB_EMAIL=nobody@example.org BB_TOKEN=not-a-token BB_KEYRING_DISABLE=1 \
  BB_API_BASE="https://127.0.0.1:$port/2.0" \
  check "TLS handshake" pr view 1 -R acme/api --json

# Without this the check above would also pass when bb never opened the connection.
if ! grep -q "SSLv3/TLS read client hello" "$work/server.log"; then
  echo "FAIL  TLS handshake: the server saw no ClientHello, so the TLS code did not run"
  sed 's/^/        /' "$work/server.log" | tail -5
  failed=1
fi

exit "$failed"
