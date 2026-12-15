package bootstrap

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha512"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"strings"
	"sync/atomic"
	"testing"

	rune "github.com/CryptoLabInc/rune"
)

// Release signatures are detached "<file>.sig" files holding an ASN.1 DER
// ECDSA signature over SHA-384 of the file bytes, i.e. the output of
// `openssl dgst -sha384 -sign key.pem -out file.sig file`.

// RUNE_ALLOW_UNSIGNED=1 lets a manifest with NO signature through (with a
// warning). It never accepts a signature that is present but invalid.
const envAllowUnsigned = "RUNE_ALLOW_UNSIGNED"

var (
	ErrNoReleaseKeys       = errors.New("signature: no release signing key built in")
	ErrSignatureMissing    = errors.New("signature: missing")
	ErrSignatureMismatch   = errors.New("signature: mismatch")
	ErrInsecureManifestURL = errors.New("manifest: URL must be https (plain http only on loopback)")
)

// Where the unsigned-manifest warning goes; tests swap it.
var unsignedWarnOut io.Writer = os.Stderr

// Test-only replacement for the embedded key set; nil means "use embedded".
var releaseKeysOverride atomic.Pointer[[]*ecdsa.PublicKey]

// ParseReleaseKeys returns every "PUBLIC KEY" PEM block in data. Text outside
// PEM blocks is ignored. Any other block type, or a key that is not ECDSA
// P-384, is an error so a bad key file cannot quietly weaken verification.
func ParseReleaseKeys(data []byte) ([]*ecdsa.PublicKey, error) {
	var keys []*ecdsa.PublicKey
	rest := data
	for {
		var block *pem.Block
		block, rest = pem.Decode(rest)
		if block == nil {
			return keys, nil
		}
		n := len(keys) + 1
		if block.Type != "PUBLIC KEY" {
			return nil, fmt.Errorf("release keys: block %d is %q, want PUBLIC KEY", n, block.Type)
		}
		pub, err := x509.ParsePKIXPublicKey(block.Bytes)
		if err != nil {
			return nil, fmt.Errorf("release keys: block %d: %w", n, err)
		}
		ec, ok := pub.(*ecdsa.PublicKey)
		if !ok || ec.Curve != elliptic.P384() {
			return nil, fmt.Errorf("release keys: block %d is not an ECDSA P-384 key", n)
		}
		keys = append(keys, ec)
	}
}

func releaseKeys() ([]*ecdsa.PublicKey, error) {
	if p := releaseKeysOverride.Load(); p != nil {
		return *p, nil
	}
	return ParseReleaseKeys(rune.ReleaseKeysPEM)
}

// UseReleaseKeysForTest replaces the trusted key set and returns a function
// that restores it. It panics outside `go test`, so it cannot be used to
// swap trust roots in a shipped binary.
func UseReleaseKeysForTest(keys ...*ecdsa.PublicKey) (restore func()) {
	if !testing.Testing() {
		panic("bootstrap: UseReleaseKeysForTest called outside tests")
	}
	k := append([]*ecdsa.PublicKey{}, keys...)
	prev := releaseKeysOverride.Swap(&k)
	return func() { releaseKeysOverride.Store(prev) }
}

// VerifyReleaseSignature checks sig against body with the built-in release
// keys; any one key verifying is enough.
func VerifyReleaseSignature(body, sig []byte) error {
	keys, err := releaseKeys()
	if err != nil {
		return err
	}
	if len(keys) == 0 {
		return ErrNoReleaseKeys
	}
	digest := sha512.Sum384(body)
	for _, k := range keys {
		if ecdsa.VerifyASN1(k, digest[:], sig) {
			return nil
		}
	}
	return ErrSignatureMismatch
}

func allowUnsigned() bool { return os.Getenv(envAllowUnsigned) == "1" }

// checkManifestURL accepts https, and plain http only for loopback hosts
// (local testing). Everything else is refused, overrides included.
func checkManifestURL(raw string) error {
	u, err := url.Parse(raw)
	if err != nil {
		return fmt.Errorf("%w: %q: %v", ErrInsecureManifestURL, raw, err)
	}
	return checkManifestURLParsed(u)
}

func checkManifestURLParsed(u *url.URL) error {
	host := u.Hostname()
	switch strings.ToLower(u.Scheme) {
	case "https":
		if host != "" {
			return nil
		}
	case "http":
		if isLoopbackHost(host) {
			return nil
		}
	}
	return fmt.Errorf("%w: %s", ErrInsecureManifestURL, u.Redacted())
}

func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// sigURL is the detached signature next to raw: same URL, path + ".sig".
func sigURL(raw string) (string, error) {
	u, err := url.Parse(raw)
	if err != nil {
		return "", err
	}
	u.Path += ".sig"
	if u.RawPath != "" {
		u.RawPath += ".sig"
	}
	return u.String(), nil
}
