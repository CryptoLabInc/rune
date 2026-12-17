#!/usr/bin/env bash
#
# Offline test for the checksums.txt signature check in bin/rune.
#
# Runs a copy of bin/rune against a fake release directory. `curl` is a PATH
# shim that serves files from that directory, so nothing touches the network.
# Keys are throwaway P-384 keys generated per run; release-keys.pem is a temp
# copy written by this script, never the repo file.
#
# Requirements: bash, openssl (OpenSSL or LibreSSL), awk, shasum or sha256sum
# Env: RUNE_SIG_TEST_WORK (default: a fresh mktemp -d, removed on exit)
#      RUNE_SIG_TEST_OPENSSL (default: openssl found on PATH)

set -euo pipefail

PASS=0
pass() { PASS=$((PASS + 1)); printf '  PASS %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; [ -n "${OUT:-}" ] && printf '  --- output ---\n%s\n' "$OUT" | sed 's/^/  /'; exit 1; }

OUT="" RC=0
run() { set +e; OUT="$("$@" 2>&1)"; RC=$?; set -e; }
assert_rc() { [ "$RC" -eq "$1" ] && pass "$2" || fail "$2 (exit $RC, want $1)"; }
assert_contains() { case "$OUT" in *"$1"*) pass "$2" ;; *) fail "$2 (missing: $1)" ;; esac; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPENSSL="${RUNE_SIG_TEST_OPENSSL:-$(command -v openssl || true)}"
[ -n "$OPENSSL" ] || { echo "missing dependency: openssl" >&2; exit 2; }

if [ -n "${RUNE_SIG_TEST_WORK:-}" ]; then
  WORK="$RUNE_SIG_TEST_WORK"; rm -rf "$WORK"; mkdir -p "$WORK"
else
  WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
fi

VERSION=v9.9.9
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)  ASSET=rune-linux-amd64 ;;
  Linux-aarch64) ASSET=rune-linux-arm64 ;;
  Darwin-arm64)  ASSET=rune-darwin-arm64 ;;
  *) echo "unsupported test platform $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac

PLUGIN="$WORK/plugin"
RELEASE="$WORK/release"
KEYS="$WORK/keys"
mkdir -p "$PLUGIN/bin" "$RELEASE/$VERSION" "$KEYS"
cp "$REPO/bin/rune" "$PLUGIN/bin/rune"

# Throwaway keys: primary, backup, and an untrusted one
for k in primary backup other; do
  "$OPENSSL" ecparam -name secp384r1 -genkey -noout -out "$KEYS/$k.key" 2>/dev/null
  "$OPENSSL" ec -in "$KEYS/$k.key" -pubout -out "$KEYS/$k.pub" 2>/dev/null
done

trust() { # trust <key>...: write release-keys.pem with those public keys
  { echo "# test release keys"; for k in "$@"; do cat "$KEYS/$k.pub"; echo; done; } >"$PLUGIN/release-keys.pem"
}

sign_sums() { # sign_sums <key>
  "$OPENSSL" dgst -sha384 -sign "$KEYS/$1.key" -out "$RELEASE/$VERSION/checksums.txt.sig" "$RELEASE/$VERSION/checksums.txt"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

make_release() {
  rm -f "$RELEASE/$VERSION"/*
  printf '#!/bin/sh\nif [ "$1" = version ]; then echo "rune %s"; exit 0; fi\necho "RAN: $*"\n' "$VERSION" >"$RELEASE/$VERSION/$ASSET"
  printf '%s  %s\n' "$(sha256_of "$RELEASE/$VERSION/$ASSET")" "$ASSET" >"$RELEASE/$VERSION/checksums.txt"
}

# curl shim: serve https://github.com/CryptoLabInc/rune/releases/download/<v>/<f>
# from $RELEASE/<v>/<f>; everything else is refused. Mimics --fail: 404 ->
# exit 22, with --write-out printing the status code.
SHIM="$WORK/shim"
mkdir -p "$SHIM"
cat >"$SHIM/curl" <<'SH'
#!/usr/bin/env bash
out="" wfmt="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --write-out|-w) wfmt="$2"; shift 2 ;;
    --max-time|--connect-timeout|--retry|--retry-delay|--retry-max-time|--header) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "$url" >>"$FAKE_CURL_LOG"
prefix="https://github.com/CryptoLabInc/rune/releases/download/"
code=404
case "$url" in
  "$prefix"*)
    rel="${url#"$prefix"}"
    case "$rel" in *checksums.txt.sig) [ -n "${FAKE_SIG_DOWN:-}" ] && code=000 ;; esac
    if [ "$code" != 000 ] && [ -f "$FAKE_RELEASE/$rel" ]; then code=200; fi
    ;;
esac
if [ "$code" = 200 ]; then
  if [ -n "$out" ]; then cp "$FAKE_RELEASE/$rel" "$out" || exit 23; else cat "$FAKE_RELEASE/$rel" || exit 23; fi
  [ -n "$wfmt" ] && printf '200'
  exit 0
fi
[ -n "$wfmt" ] && printf '%s' "$code"
if [ "$code" = 000 ]; then echo "curl: (28) Operation timed out" >&2; exit 28; fi
echo "curl: (22) The requested URL returned error: 404" >&2
exit 22
SH
chmod +x "$SHIM/curl"

# Sandbox PATH: the shim plus the tools bin/rune needs. Built per run so a
# case can drop openssl.
make_path() { # make_path <dir> [with-openssl]
  local d="$1" t p
  rm -rf "$d"; mkdir -p "$d"
  ln -s "$SHIM/curl" "$d/curl"
  for t in bash env cp mkdir cat rm rmdir date sleep mv dirname mktemp grep sed head awk sort uname cut chmod sha256sum shasum perl; do
    p="$(command -v "$t" 2>/dev/null || true)"
    case "$p" in /*) ln -s "$p" "$d/$t" ;; esac
  done
  [ "${2:-}" = with-openssl ] && ln -s "$OPENSSL" "$d/openssl"
  return 0
}
make_path "$WORK/path" with-openssl
make_path "$WORK/path-noopenssl"

export FAKE_RELEASE="$RELEASE" FAKE_CURL_LOG="$WORK/curl.log"

bootstrap() { # bootstrap [ENV=VAL...]: fresh RUNE_HOME, run `bin/rune install`
  rm -rf "$WORK/home"; mkdir -p "$WORK/home"
  run env -i HOME="$WORK/home" TMPDIR="$WORK" PATH="${TEST_PATH:-$WORK/path}" \
    FAKE_RELEASE="$FAKE_RELEASE" FAKE_CURL_LOG="$FAKE_CURL_LOG" \
    RUNE_HOME="$WORK/home/.rune" RUNE_VERSION="$VERSION" RUNE_CLI_MIN= "$@" \
    "$WORK/path/bash" "$PLUGIN/bin/rune" install
}
installed() { [ -x "$WORK/home/.rune/bin/rune" ]; }

echo "=== bin/rune checksums.txt signature ($("$OPENSSL" version)) ==="

make_release; trust primary backup; sign_sums primary
bootstrap
assert_rc 0 "valid signature (primary key) installs"
assert_contains "RAN: install" "delegates to the installed CLI"

make_release; trust primary backup; sign_sums backup
bootstrap
assert_rc 0 "valid signature (backup key) installs"

make_release; trust primary backup
bootstrap
assert_rc 1 "missing signature fails"
assert_contains "has no signature" "missing signature is reported"
installed && fail "missing signature must not install" || pass "nothing installed without a signature"

bootstrap RUNE_ALLOW_UNSIGNED=1
assert_rc 0 "missing signature + RUNE_ALLOW_UNSIGNED=1 installs"
assert_contains "WARNING: RUNE_ALLOW_UNSIGNED=1" "unsigned install warns"

make_release; trust primary backup; sign_sums other
bootstrap
assert_rc 1 "signature from an untrusted key fails"
assert_contains "signature mismatch" "wrong key is reported as a mismatch"
installed && fail "wrong-key release must not install" || pass "nothing installed for a wrong key"
bootstrap RUNE_ALLOW_UNSIGNED=1
assert_rc 1 "RUNE_ALLOW_UNSIGNED=1 does not excuse a bad signature"

make_release; trust primary; sign_sums primary
printf '%s  %s\n' "$(printf '0%.0s' {1..64})" "$ASSET" >"$RELEASE/$VERSION/checksums.txt"
bootstrap
assert_rc 1 "tampered checksums.txt fails"
assert_contains "signature mismatch" "tampering is reported as a mismatch"

make_release; trust; sign_sums primary
bootstrap
assert_rc 1 "empty release-keys.pem fails"
assert_contains "no release signing key built in" "empty key file is reported"

make_release; trust primary; sign_sums primary
TEST_PATH="$WORK/path-noopenssl" bootstrap
assert_rc 0 "missing openssl installs on the checksum alone"
assert_contains "WARNING: openssl not found" "missing openssl warns"
installed && pass "installed without openssl" || fail "missing openssl must still install"

make_release; trust primary
TEST_PATH="$WORK/path-noopenssl" bootstrap
assert_rc 1 "missing openssl does not excuse a missing signature"
assert_contains "has no signature" "missing signature is reported without openssl"

make_release; trust primary
printf 'tampered\n' >>"$RELEASE/$VERSION/$ASSET"
sign_sums primary
TEST_PATH="$WORK/path-noopenssl" bootstrap
assert_rc 1 "missing openssl still checks the binary against checksums.txt"
assert_contains "checksum mismatch" "checksum mismatch is reported without openssl"

make_release; trust primary; sign_sums primary
bootstrap FAKE_SIG_DOWN=1 RUNE_ALLOW_UNSIGNED=1
assert_rc 1 "signature download error fails even with RUNE_ALLOW_UNSIGNED=1"
assert_contains "could not download checksums.txt.sig" "download error is reported"

# Signed checksums still gate the binary itself
make_release; trust primary
printf 'tampered\n' >>"$RELEASE/$VERSION/$ASSET"
sign_sums primary
bootstrap
assert_rc 1 "binary not matching signed checksums fails"
assert_contains "checksum mismatch" "checksum compare still runs after the signature"

if grep -v '^https://github.com/CryptoLabInc/rune/releases/download/' "$FAKE_CURL_LOG" >/dev/null 2>&1; then
  fail "unexpected URL requested: $(grep -v '^https://github.com/CryptoLabInc/rune/releases/download/' "$FAKE_CURL_LOG" | head -1)"
fi
pass "only release-download URLs were requested (served by the shim)"

echo "ALL PASS - $PASS checks"
