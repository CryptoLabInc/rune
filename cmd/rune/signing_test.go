package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha512"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	"github.com/CryptoLabInc/rune/internal/bootstrap"
)

// testReleaseKey is a throwaway key trusted for this package's tests only.
var testReleaseKey *ecdsa.PrivateKey

func TestMain(m *testing.M) {
	k, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		panic(err)
	}
	testReleaseKey = k
	restore := bootstrap.UseReleaseKeysForTest(&k.PublicKey)
	code := m.Run()
	restore()
	os.Exit(code)
}

// signed answers "<path>.sig" by replaying the request for <path> through h
// and signing the response with testReleaseKey, like a signed release.
func signed(h http.Handler) http.Handler {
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
			http.NotFound(w, r)
			return
		}
		d := sha512.Sum384(rec.Body.Bytes())
		sig, err := ecdsa.SignASN1(rand.Reader, testReleaseKey, d[:])
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_, _ = w.Write(sig)
	})
}
