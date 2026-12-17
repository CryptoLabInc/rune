#!/usr/bin/env bash
#
# Offline test for .github/scripts/release-signing.sh (used by
# release-rune-cli.yml). `gh` is a PATH shim backed by a local directory, and
# keys are throwaway P-384 keys generated per run. No network, no real key.
#
# Requirements: bash, openssl, awk, shasum or sha256sum
# Env: RELEASE_SIG_TEST_WORK (default: a fresh mktemp -d, removed on exit)

set -euo pipefail

PASS=0
pass() { PASS=$((PASS + 1)); printf '  PASS %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; [ -n "${OUT:-}" ] && printf '  --- output ---\n%s\n' "$OUT" | sed 's/^/  /'; exit 1; }

OUT="" RC=0
run() { set +e; OUT="$("$@" 2>&1)"; RC=$?; set -e; }
assert_rc() { [ "$RC" -eq "$1" ] && pass "$2" || fail "$2 (exit $RC, want $1)"; }
assert_fails() { [ "$RC" -ne 0 ] && pass "$1" || fail "$1 (exit 0, want failure)"; }
assert_contains() { case "$OUT" in *"$1"*) pass "$2" ;; *) fail "$2 (missing: $1)" ;; esac; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO/.github/scripts/release-signing.sh"
command -v openssl >/dev/null 2>&1 || { echo "missing dependency: openssl" >&2; exit 2; }

if [ -n "${RELEASE_SIG_TEST_WORK:-}" ]; then
  WORK="$RELEASE_SIG_TEST_WORK"; rm -rf "$WORK"; mkdir -p "$WORK"
else
  WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
fi
KEYS="$WORK/keys"
mkdir -p "$KEYS" "$WORK/bin" "$WORK/tmp"
export TMPDIR="$WORK/tmp"

for k in primary backup other; do
  openssl ecparam -name secp384r1 -genkey -noout -out "$KEYS/$k.key" 2>/dev/null
  openssl ec -in "$KEYS/$k.key" -pubout -out "$KEYS/$k.pub" 2>/dev/null
done
trust() { # trust <out> <key>...
  local out=$1; shift
  { echo "# test keys"; for k in "$@"; do cat "$KEYS/$k.pub"; done; } >"$out"
}
trust "$WORK/release-keys.pem" primary backup
trust "$WORK/empty-keys.pem"
sign() { openssl dgst -sha384 -sign "$KEYS/$1.key" -out "$3" "$2"; } # sign <key> <file> <sig>
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# gh shim: releases live in $GH_STATE/<tag>/{draft,prerelease,assets/}
export GH_STATE="$WORK/gh"
cat >"$WORK/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[ -z "${GH_STUB_FAIL:-}" ] || { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
[ "$1" = release ] || { echo "gh stub: unsupported $*" >&2; exit 2; }
sub=$2; tag=$3; shift 3
rel="$GH_STATE/$tag"
args=()
while [ $# -gt 0 ]; do case "$1" in --repo) shift 2 ;; *) args+=("$1"); shift ;; esac; done
set -- "${args[@]+"${args[@]}"}"
if [ ! -d "$rel" ]; then echo "release not found" >&2; exit 1; fi
case "$sub" in
  view)
    case "$*" in
      "--json isDraft --jq .isDraft") cat "$rel/draft" ;;
      *) echo "gh stub: unsupported view $*" >&2; exit 2 ;;
    esac ;;
  download)
    dir="" pats=()
    while [ $# -gt 0 ]; do
      case "$1" in --dir) dir=$2; shift 2 ;; --pattern) pats+=("$2"); shift 2 ;; *) echo "gh stub: bad arg $1" >&2; exit 2 ;; esac
    done
    mkdir -p "$dir"; n=0
    for f in "$rel"/assets/*; do
      [ -f "$f" ] || continue
      b=$(basename "$f")
      for p in "${pats[@]}"; do
        # shellcheck disable=SC2053
        if [[ $b == $p ]]; then cp "$f" "$dir/$b"; n=$((n + 1)); break; fi
      done
    done
    [ "$n" -gt 0 ] || { echo "no assets match the file pattern" >&2; exit 1; } ;;
  upload)
    for f in "$@"; do case "$f" in --clobber) ;; *) cp "$f" "$rel/assets/" ;; esac; done ;;
  edit)
    [ "$*" = "--draft=false --prerelease" ] || { echo "gh stub: unsupported edit $*" >&2; exit 2; }
    echo false >"$rel/draft"; touch "$rel/prerelease" ;;
  *) echo "gh stub: unsupported release $sub" >&2; exit 2 ;;
esac
SH
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

new_release() { # new_release <tag> <draft:true|false>
  rm -rf "${GH_STATE:?}/$1"; mkdir -p "$GH_STATE/$1/assets"
  echo "$2" >"$GH_STATE/$1/draft"
  printf '{"version": 1}\n' >"$GH_STATE/$1/assets/manifest.json"
  printf 'abc  rune-linux-amd64\n' >"$GH_STATE/$1/assets/checksums.txt"
}
key_pem() { cat "$KEYS/$1.key"; }

echo "=== verify ==="
f="$WORK/file"; printf 'hello\n' >"$f"
sign primary "$f" "$f.sig"
run bash "$SCRIPT" verify "$WORK/release-keys.pem" "$f" "$f.sig"; assert_rc 0 "primary key verifies"
sign backup "$f" "$f.sig"
run bash "$SCRIPT" verify "$WORK/release-keys.pem" "$f" "$f.sig"; assert_rc 0 "backup key verifies"
sign other "$f" "$f.sig"
run bash "$SCRIPT" verify "$WORK/release-keys.pem" "$f" "$f.sig"; assert_rc 1 "untrusted key fails"
sign primary "$f" "$f.sig"; printf 'x' >>"$f"
run bash "$SCRIPT" verify "$WORK/release-keys.pem" "$f" "$f.sig"; assert_rc 1 "tampered file fails"
run bash "$SCRIPT" verify "$WORK/empty-keys.pem" "$f" "$f.sig"; assert_rc 2 "empty key file fails with 2"

echo "=== guard ==="
rm -rf "$GH_STATE"; mkdir -p "$GH_STATE"
run bash "$SCRIPT" guard v1.0.0; assert_rc 0 "no release: ok"
new_release v1.0.0 false
run bash "$SCRIPT" guard v1.0.0; assert_fails "published release refused"; assert_contains "already published" "says published"
new_release v1.0.0 true
run bash "$SCRIPT" guard v1.0.0; assert_fails "stale draft refused"; assert_contains "draft release" "says draft"
run env GH_STUB_FAIL=1 bash "$SCRIPT" guard v1.0.0; assert_fails "gh error fails closed"

echo "=== sign ==="
new_release v1.0.0 true
run env RELEASE_SIGNING_KEY="$(key_pem primary)" bash "$SCRIPT" sign "$WORK/release-keys.pem" v1.0.0 manifest.json checksums.txt
assert_rc 0 "sign with trusted key"
for a in manifest.json checksums.txt; do
  run bash "$SCRIPT" verify "$WORK/release-keys.pem" "$GH_STATE/v1.0.0/assets/$a" "$GH_STATE/v1.0.0/assets/$a.sig"
  assert_rc 0 "uploaded $a.sig verifies"
done
if ls "$TMPDIR" | grep -q .; then fail "sign left files in TMPDIR: $(ls "$TMPDIR")"; else pass "no key or temp files left behind"; fi

new_release v1.0.1 true
run env RELEASE_SIGNING_KEY="$(key_pem other)" bash "$SCRIPT" sign "$WORK/release-keys.pem" v1.0.1 manifest.json checksums.txt
assert_fails "sign with an untrusted key fails"; assert_contains "does not verify" "reports self-check failure"
[ ! -e "$GH_STATE/v1.0.1/assets/manifest.json.sig" ] && pass "nothing uploaded for a wrong key" || fail "wrong-key signature was uploaded"
if ls "$TMPDIR" | grep -q .; then fail "failed sign left files in TMPDIR"; else pass "key removed after a failed sign"; fi

run env RELEASE_SIGNING_KEY="$(key_pem primary)" bash "$SCRIPT" sign "$WORK/empty-keys.pem" v1.0.1 manifest.json
assert_fails "sign refuses when the key file is empty"

new_release v1.0.2 false
run env RELEASE_SIGNING_KEY="$(key_pem primary)" bash "$SCRIPT" sign "$WORK/release-keys.pem" v1.0.2 manifest.json
assert_fails "sign refuses a published release"
run env RELEASE_SIGNING_KEY= bash "$SCRIPT" sign "$WORK/release-keys.pem" v1.0.1 manifest.json
assert_fails "sign refuses an empty RELEASE_SIGNING_KEY"

echo "=== publish ==="
run bash "$SCRIPT" publish "$WORK/release-keys.pem" v1.0.0 manifest.json checksums.txt
assert_rc 0 "publish a signed draft"
[ "$(cat "$GH_STATE/v1.0.0/draft")" = false ] && [ -e "$GH_STATE/v1.0.0/prerelease" ] && pass "now published as prerelease" || fail "draft not published"
run bash "$SCRIPT" publish "$WORK/release-keys.pem" v1.0.0 manifest.json checksums.txt
assert_fails "publish refuses an already published release"

new_release v1.0.3 true
run bash "$SCRIPT" publish "$WORK/release-keys.pem" v1.0.3 manifest.json checksums.txt
assert_fails "publish refuses an unsigned draft"
[ "$(cat "$GH_STATE/v1.0.3/draft")" = true ] && pass "unsigned draft stays a draft" || fail "unsigned draft was published"

run env RELEASE_SIGNING_KEY="$(key_pem primary)" bash "$SCRIPT" sign "$WORK/release-keys.pem" v1.0.3 manifest.json checksums.txt
printf '{"version": 1, "x": 1}\n' >"$GH_STATE/v1.0.3/assets/manifest.json"
run bash "$SCRIPT" publish "$WORK/release-keys.pem" v1.0.3 manifest.json checksums.txt
assert_fails "publish refuses an asset changed after signing"

echo "=== verify-downstream ==="
mk_downstream() {
  local d="$WORK/ds"
  rm -rf "$d"; mkdir -p "$d/runed" "$d/mcp"
  for a in ubuntu-24.04-amd64 ubuntu-24.04-arm64 mac-14-arm64; do
    local t="runed-v1.0.0-$a.tar.gz"
    printf 'runed %s\n' "$a" >"$d/runed/$t"
    (cd "$d/runed" && printf '%s  %s\n' "$(sha256_of "$t")" "$t" >"$t.sha256")
    sign primary "$d/runed/$t.sha256" "$d/runed/$t.sha256.sig"
    local m="rune-mcp-${a%-*}-${a##*-}"
    printf 'rune-mcp %s\n' "$a" >"$d/mcp/$m"
    printf '%s  %s\n' "$(sha256_of "$d/mcp/$m")" "$m" >>"$d/mcp/checksums.txt"
  done
  sign primary "$d/mcp/checksums.txt" "$d/mcp/checksums.txt.sig"
}
ds() { run bash "$SCRIPT" verify-downstream "$WORK/release-keys.pem" "$WORK/ds/runed" "$WORK/ds/mcp" "$WORK/ds/verified"; }

mk_downstream; ds
assert_rc 0 "signed downstream assets verify"
[ "$(wc -l <"$WORK/ds/verified" | tr -d ' ')" = 6 ] && pass "6 verified hashes written" || fail "verified list: $(cat "$WORK/ds/verified")"
want="$(sha256_of "$WORK/ds/runed/runed-v1.0.0-mac-14-arm64.tar.gz")  runed-v1.0.0-mac-14-arm64.tar.gz"
grep -qxF "$want" "$WORK/ds/verified" && pass "verified list holds the recomputed hash" || fail "missing: $want"

mk_downstream; rm "$WORK/ds/runed/runed-v1.0.0-mac-14-arm64.tar.gz.sha256.sig"; ds
assert_fails "missing runed .sha256.sig fails"; assert_contains "missing signature" "reports missing signature"
mk_downstream; sign other "$WORK/ds/runed/runed-v1.0.0-mac-14-arm64.tar.gz.sha256" "$WORK/ds/runed/runed-v1.0.0-mac-14-arm64.tar.gz.sha256.sig"; ds
assert_fails "runed hash file signed by an untrusted key fails"
mk_downstream; printf 'x' >>"$WORK/ds/runed/runed-v1.0.0-ubuntu-24.04-amd64.tar.gz"; ds
assert_fails "tampered runed tarball fails"; assert_contains "sha256 mismatch" "reports runed mismatch"
mk_downstream; rm "$WORK/ds/runed/runed-v1.0.0-ubuntu-24.04-amd64.tar.gz"; ds
assert_fails "runed hash file without its tarball fails"
mk_downstream; printf 'x' >>"$WORK/ds/mcp/rune-mcp-ubuntu-24.04-arm64"; ds
assert_fails "tampered rune-mcp binary fails"; assert_contains "sha256 mismatch" "reports rune-mcp mismatch"
mk_downstream; rm "$WORK/ds/mcp/rune-mcp-mac-14-arm64"; ds
assert_fails "rune-mcp binary missing fails"
mk_downstream; rm "$WORK/ds/mcp/checksums.txt.sig"; ds
assert_fails "missing rune-mcp checksums.txt.sig fails"
mk_downstream; printf '%s  %s\n' "$(printf '0%.0s' {1..64})" extra >>"$WORK/ds/mcp/checksums.txt"; ds
assert_fails "rune-mcp checksums.txt changed after signing fails"
mk_downstream; rm -f "$WORK/ds/verified"; run bash "$SCRIPT" verify-downstream "$WORK/empty-keys.pem" "$WORK/ds/runed" "$WORK/ds/mcp" "$WORK/ds/verified"
assert_fails "empty key file fails downstream verification"
[ ! -e "$WORK/ds/verified" ] && pass "no verified list written on failure" || fail "verified list written despite failure"

echo "ALL PASS - $PASS checks"
