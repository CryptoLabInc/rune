#!/usr/bin/env bash
#
# Release signing helpers for .github/workflows/release-rune-cli.yml.
#
# Signatures are detached "<file>.sig" files: DER ECDSA P-384 over SHA-384
# of the file bytes (`openssl dgst -sha384 -sign`). They are checked against
# every PUBLIC KEY block in release-keys.pem; one match is enough.
#
# Usage:
#   release-signing.sh verify <keys.pem> <file> <sig>
#   release-signing.sh guard <tag>
#   release-signing.sh sign <keys.pem> <tag> <asset>...
#   release-signing.sh publish <keys.pem> <tag> <asset>...
#   release-signing.sh verify-downstream <keys.pem> <runed-dir> <rune-mcp-dir> <out>
#
# guard/sign/publish call `gh release` for the repo in GH_REPO (or the
# current checkout). sign reads the private key from RELEASE_SIGNING_KEY.

set -euo pipefail

die() { echo "::error::$*" >&2; exit 1; }

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# verify <keys.pem> <file> <sig>: 0 = a key verifies, 1 = none does,
# 2 = key file has no key.
cmd_verify() {
  local keys=$1 file=$2 sig=$3 dir blk n=0 rc=1
  [ -f "$keys" ] || { echo "release keys file not found: $keys" >&2; return 2; }
  [ -f "$sig" ] || { echo "signature not found: $sig" >&2; return 1; }
  dir=$(mktemp -d)
  awk -v dir="$dir" '
    /^-----BEGIN PUBLIC KEY-----/ { n++; out = dir "/key" n ".pem"; inblk = 1 }
    inblk { print > out }
    /^-----END PUBLIC KEY-----/ { if (inblk) close(out); inblk = 0 }
  ' "$keys"
  for blk in "$dir"/key*.pem; do
    [ -f "$blk" ] || continue
    n=$((n + 1))
    if openssl dgst -sha384 -verify "$blk" -signature "$sig" "$file" >/dev/null 2>&1; then
      rc=0
      break
    fi
  done
  rm -rf "$dir"
  if [ "$n" -eq 0 ]; then
    echo "no release signing key in $keys" >&2
    return 2
  fi
  return "$rc"
}

# release_state <tag>: prints "draft", "published" or "none".
release_state() {
  local tag=$1 out err rc=0
  err=$(mktemp)
  out=$(gh release view "$tag" --json isDraft --jq .isDraft 2>"$err") || rc=$?
  if [ "$rc" -ne 0 ]; then
    if grep -qi 'not found' "$err"; then
      rm -f "$err"
      echo none
      return 0
    fi
    cat "$err" >&2
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  case "$out" in
    true) echo draft ;;
    false) echo published ;;
    *) echo "unexpected isDraft value for $tag: $out" >&2; return 1 ;;
  esac
}

# guard <tag>: refuse to build a release for a tag that already has one.
cmd_guard() {
  local tag=$1 state
  state=$(release_state "$tag") || die "cannot look up release $tag"
  case "$state" in
    none) echo "No release exists for $tag yet." ;;
    published) die "release $tag is already published; refusing to rebuild or overwrite it. Tag a new version." ;;
    draft) die "a draft release for $tag already exists (left by an earlier run). Delete that draft and re-run." ;;
  esac
}

require_draft() {
  local tag=$1 state
  state=$(release_state "$tag") || die "cannot look up release $tag"
  [ "$state" = draft ] || die "release $tag is $state, expected a draft"
}

# sign <keys.pem> <tag> <asset>...: sign each draft asset with
# RELEASE_SIGNING_KEY, self-check every signature against <keys.pem>, then
# upload the .sig files. The key file never outlives this function.
cmd_sign() {
  local keys=$1 tag=$2 work key f rc
  shift 2
  [ "$#" -gt 0 ] || die "sign: no assets given"
  [ -n "${RELEASE_SIGNING_KEY:-}" ] || die "RELEASE_SIGNING_KEY is empty"
  require_draft "$tag"

  work=$(umask 077 && mktemp -d)
  key="$work/signing-key.pem"
  # shellcheck disable=SC2064
  trap "rm -f '$key'; rm -rf '$work'" EXIT
  (umask 077 && printf '%s\n' "$RELEASE_SIGNING_KEY" >"$key")

  mkdir -p "$work/assets"
  local pats=()
  for f in "$@"; do pats+=(--pattern "$f"); done
  gh release download "$tag" --dir "$work/assets" "${pats[@]}"

  for f in "$@"; do
    [ -f "$work/assets/$f" ] || die "asset $f not found on draft $tag"
    openssl dgst -sha384 -sign "$key" -out "$work/assets/$f.sig" "$work/assets/$f"
  done
  if command -v shred >/dev/null 2>&1; then shred -u "$key"; else rm -f "$key"; fi

  for f in "$@"; do
    rc=0
    cmd_verify "$keys" "$work/assets/$f" "$work/assets/$f.sig" || rc=$?
    case "$rc" in
      0) echo "signed and verified: $f" ;;
      2) die "$keys has no release key; refusing to upload signatures" ;;
      *) die "signature for $f does not verify against $keys (wrong RELEASE_SIGNING_KEY?)" ;;
    esac
  done

  local sigs=()
  for f in "$@"; do sigs+=("$work/assets/$f.sig"); done
  gh release upload "$tag" "${sigs[@]}" --clobber
  rm -rf "$work"
  trap - EXIT
}

# publish <keys.pem> <tag> <asset>...: re-check each asset's signature as
# it sits on the draft, then publish the draft as a prerelease.
cmd_publish() {
  local keys=$1 tag=$2 work f rc
  shift 2
  [ "$#" -gt 0 ] || die "publish: no assets given"
  require_draft "$tag"

  work=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" EXIT
  local pats=()
  for f in "$@"; do pats+=(--pattern "$f" --pattern "$f.sig"); done
  gh release download "$tag" --dir "$work" "${pats[@]}"
  for f in "$@"; do
    [ -f "$work/$f" ] || die "asset $f missing from draft $tag"
    [ -f "$work/$f.sig" ] || die "signature $f.sig missing from draft $tag"
    rc=0
    cmd_verify "$keys" "$work/$f" "$work/$f.sig" || rc=$?
    [ "$rc" -eq 0 ] || die "signature check failed for $f on draft $tag"
  done

  gh release edit "$tag" --draft=false --prerelease
  echo "Published $tag as a prerelease."
}

# verify-downstream <keys.pem> <runed-dir> <rune-mcp-dir> <out>
#
# runed-dir: every runed *.tar.gz with its .tar.gz.sha256 and .sha256.sig.
# rune-mcp-dir: checksums.txt, checksums.txt.sig and every file it lists.
# Each hash file's signature must verify, and every asset is re-hashed and
# compared. On success <out> lists "<sha256>  <name>" computed here, which
# is what the manifest is built from.
cmd_verify_downstream() {
  local keys=$1 runed=$2 mcp=$3 out=$4 tmp f name sumfile expected actual listed rc n
  tmp=$(mktemp)
  # shellcheck disable=SC2064
  trap "rm -f '$tmp'" EXIT

  check_sig() { # check_sig <file> <sig>
    [ -f "$2" ] || die "missing signature $(basename "$2")"
    rc=0
    cmd_verify "$keys" "$1" "$2" || rc=$?
    [ "$rc" -eq 0 ] || die "signature check failed for $(basename "$1")"
  }

  # runed
  n=0
  for f in "$runed"/*.tar.gz; do
    [ -f "$f" ] || continue
    n=$((n + 1))
    name=$(basename "$f")
    sumfile="$f.sha256"
    [ -f "$sumfile" ] || die "runed: $name has no $name.sha256"
    check_sig "$sumfile" "$sumfile.sig"
    expected=$(awk 'NR == 1 {print tolower($1)}' "$sumfile")
    listed=$(awk 'NR == 1 {print $2}' "$sumfile")
    listed=${listed#\*}
    if [ -n "$listed" ] && [ "$(basename "$listed")" != "$name" ]; then
      die "runed: $name.sha256 names $listed"
    fi
    actual=$(sha256_of "$f")
    [ -n "$expected" ] && [ "$actual" = "$expected" ] || die "runed: sha256 mismatch for $name (listed ${expected:-none}, got $actual)"
    printf '%s  %s\n' "$actual" "$name" >>"$tmp"
  done
  [ "$n" -gt 0 ] || die "runed: no *.tar.gz assets in $runed"
  for sumfile in "$runed"/*.tar.gz.sha256; do
    [ -f "$sumfile" ] || continue
    [ -f "${sumfile%.sha256}" ] || die "runed: $(basename "$sumfile") has no matching tarball"
  done

  # rune-mcp
  [ -f "$mcp/checksums.txt" ] || die "rune-mcp: checksums.txt missing"
  check_sig "$mcp/checksums.txt" "$mcp/checksums.txt.sig"
  n=0
  while read -r expected name _; do
    [ -n "${expected:-}" ] || continue
    name=${name#\*}
    case "$name" in ''|*/*) die "rune-mcp: bad checksums.txt entry '$name'" ;; esac
    [ -f "$mcp/$name" ] || die "rune-mcp: $name listed in checksums.txt but not downloaded"
    actual=$(sha256_of "$mcp/$name")
    expected=$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')
    [ "$actual" = "$expected" ] || die "rune-mcp: sha256 mismatch for $name (listed $expected, got $actual)"
    printf '%s  %s\n' "$actual" "$name" >>"$tmp"
    n=$((n + 1))
  done <"$mcp/checksums.txt"
  [ "$n" -gt 0 ] || die "rune-mcp: checksums.txt lists no assets"

  mv "$tmp" "$out"
  trap - EXIT
  echo "Verified $(wc -l <"$out" | tr -d ' ') downstream assets."
}

main() {
  local cmd=${1:-}
  shift || true
  case "$cmd" in
    verify)
      [ "$#" -eq 3 ] || die "usage: verify <keys.pem> <file> <sig>"
      cmd_verify "$@" ;;
    guard)
      [ "$#" -eq 1 ] || die "usage: guard <tag>"
      cmd_guard "$@" ;;
    sign)
      [ "$#" -ge 3 ] || die "usage: sign <keys.pem> <tag> <asset>..."
      cmd_sign "$@" ;;
    publish)
      [ "$#" -ge 3 ] || die "usage: publish <keys.pem> <tag> <asset>..."
      cmd_publish "$@" ;;
    verify-downstream)
      [ "$#" -eq 4 ] || die "usage: verify-downstream <keys.pem> <runed-dir> <rune-mcp-dir> <out>"
      cmd_verify_downstream "$@" ;;
    *)
      die "unknown command '${cmd}' (verify|guard|sign|publish|verify-downstream)" ;;
  esac
}

main "$@"
