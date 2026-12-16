package bootstrap

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha512"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	rune "github.com/CryptoLabInc/rune"
)

// newTestKey returns a throwaway P-384 key generated for this test run.
func newTestKey(t testing.TB) *ecdsa.PrivateKey {
	t.Helper()
	k, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return k
}

// useTestKey installs a fresh throwaway key as the only trusted release key
// for the duration of the test and returns it for signing.
func useTestKey(t testing.TB) *ecdsa.PrivateKey {
	t.Helper()
	k := newTestKey(t)
	restore := UseReleaseKeysForTest(&k.PublicKey)
	t.Cleanup(restore)
	return k
}

func signBytes(t testing.TB, k *ecdsa.PrivateKey, body []byte) []byte {
	t.Helper()
	d := sha512.Sum384(body)
	sig, err := ecdsa.SignASN1(rand.Reader, k, d[:])
	if err != nil {
		t.Fatal(err)
	}
	return sig
}

func pubPEM(t testing.TB, pub any) []byte {
	t.Helper()
	der, err := x509.MarshalPKIXPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: der})
}

// signedHandler answers "<path>.sig" by replaying the request for <path>
// through h and signing what it returned; other requests go to h as-is.
func signedHandler(t testing.TB, k *ecdsa.PrivateKey, h http.Handler) http.Handler {
	t.Helper()
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, ".sig") {
			h.ServeHTTP(w, r)
			return
		}
		inner := r.Clone(r.Context())
		inner.URL.Path = strings.TrimSuffix(r.URL.Path, ".sig")
		inner.URL.RawPath = ""
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, inner)
		if rec.Code != http.StatusOK {
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
		_, _ = w.Write(signBytes(t, k, rec.Body.Bytes()))
	})
}

func TestParseReleaseKeys(t *testing.T) {
	k1, k2 := newTestKey(t), newTestKey(t)

	t.Run("comments only gives zero keys", func(t *testing.T) {
		keys, err := ParseReleaseKeys([]byte("# nothing here yet\n\n# still nothing\n"))
		if err != nil || len(keys) != 0 {
			t.Fatalf("keys=%d err=%v, want 0 keys and no error", len(keys), err)
		}
	})

	t.Run("two P-384 keys with text around them", func(t *testing.T) {
		var b bytes.Buffer
		b.WriteString("# primary\n")
		b.Write(pubPEM(t, &k1.PublicKey))
		b.WriteString("\n# backup\n")
		b.Write(pubPEM(t, &k2.PublicKey))
		keys, err := ParseReleaseKeys(b.Bytes())
		if err != nil {
			t.Fatal(err)
		}
		if len(keys) != 2 || !keys[0].Equal(&k1.PublicKey) || !keys[1].Equal(&k2.PublicKey) {
			t.Fatalf("parsed keys do not match input (n=%d)", len(keys))
		}
	})

	t.Run("P-256 key rejected", func(t *testing.T) {
		p256, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		data := append(pubPEM(t, &k1.PublicKey), pubPEM(t, &p256.PublicKey)...)
		if _, err := ParseReleaseKeys(data); err == nil || !strings.Contains(err.Error(), "P-384") {
			t.Fatalf("want a P-384 error for a P-256 key, got %v", err)
		}
	})

	t.Run("non-ECDSA key rejected", func(t *testing.T) {
		pub, _, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := ParseReleaseKeys(pubPEM(t, pub)); err == nil {
			t.Fatal("want an error for an Ed25519 key")
		}
	})

	t.Run("private key block rejected", func(t *testing.T) {
		der, err := x509.MarshalPKCS8PrivateKey(k1)
		if err != nil {
			t.Fatal(err)
		}
		data := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
		if _, err := ParseReleaseKeys(data); err == nil {
			t.Fatal("want an error for a PRIVATE KEY block")
		}
	})
}

// The committed key file must hold the primary and backup keys.
func TestEmbeddedReleaseKeysParse(t *testing.T) {
	keys, err := ParseReleaseKeys(rune.ReleaseKeysPEM)
	if err != nil {
		t.Fatalf("release-keys.pem: %v", err)
	}
	if len(keys) != 2 {
		t.Fatalf("release-keys.pem holds %d keys, want 2 (primary and backup)", len(keys))
	}
}

func TestVerifyReleaseSignature(t *testing.T) {
	body := []byte(`{"version":1}`)

	t.Run("valid", func(t *testing.T) {
		k := useTestKey(t)
		if err := VerifyReleaseSignature(body, signBytes(t, k, body)); err != nil {
			t.Fatalf("valid signature rejected: %v", err)
		}
	})

	t.Run("backup key also accepted", func(t *testing.T) {
		primary, backup := newTestKey(t), newTestKey(t)
		t.Cleanup(UseReleaseKeysForTest(&primary.PublicKey, &backup.PublicKey))
		if err := VerifyReleaseSignature(body, signBytes(t, backup, body)); err != nil {
			t.Fatalf("backup-key signature rejected: %v", err)
		}
	})

	t.Run("wrong key", func(t *testing.T) {
		useTestKey(t)
		other := newTestKey(t)
		err := VerifyReleaseSignature(body, signBytes(t, other, body))
		if !errors.Is(err, ErrSignatureMismatch) {
			t.Fatalf("want ErrSignatureMismatch, got %v", err)
		}
	})

	t.Run("tampered body", func(t *testing.T) {
		k := useTestKey(t)
		sig := signBytes(t, k, body)
		err := VerifyReleaseSignature([]byte(`{"version":2}`), sig)
		if !errors.Is(err, ErrSignatureMismatch) {
			t.Fatalf("want ErrSignatureMismatch, got %v", err)
		}
	})

	t.Run("zero keys", func(t *testing.T) {
		t.Cleanup(UseReleaseKeysForTest())
		k := newTestKey(t)
		err := VerifyReleaseSignature(body, signBytes(t, k, body))
		if !errors.Is(err, ErrNoReleaseKeys) || !strings.Contains(err.Error(), "no release signing key built in") {
			t.Fatalf("want ErrNoReleaseKeys, got %v", err)
		}
	})
}

// Signatures made by `openssl dgst -sha384 -sign` must verify in Go.
func TestVerifyReleaseSignature_OpenSSLInterop(t *testing.T) {
	openssl, err := exec.LookPath("openssl")
	if err != nil {
		t.Skip("openssl not installed")
	}
	k := useTestKey(t)
	dir := t.TempDir()
	der, err := x509.MarshalPKCS8PrivateKey(k)
	if err != nil {
		t.Fatal(err)
	}
	keyPath := filepath.Join(dir, "key.pem")
	if err := os.WriteFile(keyPath, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
	body := []byte(fullManifestJSON(""))
	bodyPath := filepath.Join(dir, "manifest.json")
	if err := os.WriteFile(bodyPath, body, 0o644); err != nil {
		t.Fatal(err)
	}
	sigPath := bodyPath + ".sig"
	out, err := exec.Command(openssl, "dgst", "-sha384", "-sign", keyPath, "-out", sigPath, bodyPath).CombinedOutput()
	if err != nil {
		t.Fatalf("openssl sign: %v\n%s", err, out)
	}
	sig, err := os.ReadFile(sigPath)
	if err != nil {
		t.Fatal(err)
	}
	if err := VerifyReleaseSignature(body, sig); err != nil {
		t.Fatalf("openssl signature rejected: %v", err)
	}

	// And the other direction: a Go signature verifies with openssl.
	pubPath := filepath.Join(dir, "pub.pem")
	if err := os.WriteFile(pubPath, pubPEM(t, &k.PublicKey), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(sigPath, signBytes(t, k, body), 0o644); err != nil {
		t.Fatal(err)
	}
	out, err = exec.Command(openssl, "dgst", "-sha384", "-verify", pubPath, "-signature", sigPath, bodyPath).CombinedOutput()
	if err != nil {
		t.Fatalf("openssl verify of Go signature: %v\n%s", err, out)
	}
}

func TestCheckManifestURL(t *testing.T) {
	ok := []string{
		"https://github.com/CryptoLabInc/rune/releases/latest/download/manifest.json",
		"http://127.0.0.1:8080/manifest.json",
		"http://127.1.2.3/manifest.json",
		"http://localhost:9000/manifest.json",
		"http://LOCALHOST/manifest.json",
		"http://[::1]:8080/manifest.json",
	}
	bad := []string{
		"http://example.com/manifest.json",
		"http://10.0.0.1/manifest.json",
		"http://localhost.example.com/manifest.json",
		"file:///tmp/manifest.json",
		"ftp://example.com/manifest.json",
		"https:///manifest.json",
		"manifest.json",
	}
	for _, u := range ok {
		if err := checkManifestURL(u); err != nil {
			t.Errorf("%s: unexpected rejection: %v", u, err)
		}
	}
	for _, u := range bad {
		if err := checkManifestURL(u); err == nil {
			t.Errorf("%s: accepted, want rejection", u)
		}
	}
}
