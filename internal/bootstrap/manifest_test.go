package bootstrap

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// fastRetry compresses the retry backoff so tests that exercise the retry
// path don't sleep for real seconds. It restores the original on cleanup.
func fastRetry(t *testing.T) {
	t.Helper()
	orig := downloadRetryBackoff
	downloadRetryBackoff = time.Millisecond
	t.Cleanup(func() { downloadRetryBackoff = orig })
}

func fullManifestJSON(extraFields string) string {
	return fmt.Sprintf(`{
		"version": 1,
		"rune_mcp_version": "v0.1.0",
		"runed_version": "v0.1.0-alpha.1",
		"platforms": {
			"%[1]s": {
				"runed":    {"url": "https://example/runed-%[1]s",    "sha256": "aaa", "size": 8123456},
				"rune_mcp": {"url": "https://example/rune-mcp-%[1]s", "sha256": "ccc", "size": 16234567}
			}
		}%[2]s
	}`, PlatformTuple(), extraFields)
}

func TestFetchManifest_HappyPath(t *testing.T) {
	k := useTestKey(t)
	srv := httptest.NewServer(signedHandler(t, k, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(fullManifestJSON("")))
	})))
	defer srv.Close()

	m, err := FetchManifest(context.Background(), srv.URL, nil)
	if err != nil {
		t.Fatalf("FetchManifest: %v", err)
	}
	if m.Version != 1 {
		t.Errorf("Version = %d, want 1", m.Version)
	}
	if m.RuneMCPVersion != "v0.1.0" {
		t.Errorf("RuneMCPVersion = %q", m.RuneMCPVersion)
	}
	if m.RunedVersion != "v0.1.0-alpha.1" {
		t.Errorf("RunedVersion = %q", m.RunedVersion)
	}
	arts, err := m.ArtifactsForCurrentPlatform()
	if err != nil {
		t.Fatalf("ArtifactsForCurrentPlatform: %v", err)
	}
	if arts.Runed.SHA256 != "aaa" || arts.RuneMCP.SHA256 != "ccc" {
		t.Errorf("artifact SHA256s mismatch: %+v", arts)
	}
	if !strings.HasPrefix(arts.RuneMCP.URL, "https://example/rune-mcp-") {
		t.Errorf("rune_mcp URL: %q", arts.RuneMCP.URL)
	}
}

func TestFetchManifest_EnvOverride(t *testing.T) {
	k := useTestKey(t)
	served := false
	srv := httptest.NewServer(signedHandler(t, k, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		served = true
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(fullManifestJSON("")))
	})))
	defer srv.Close()

	t.Setenv(envManifest, srv.URL)
	if _, err := FetchManifest(context.Background(), "https://default/manifest.json", nil); err != nil {
		t.Fatalf("FetchManifest: %v", err)
	}
	if !served {
		t.Errorf("env override should have routed to httptest server")
	}
}

func TestFetchManifest_RejectsUnsupportedVersion(t *testing.T) {
	k := useTestKey(t)
	body := strings.Replace(fullManifestJSON(""), `"version": 1`, `"version": 99`, 1)
	srv := httptest.NewServer(signedHandler(t, k, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(body))
	})))
	defer srv.Close()

	_, err := FetchManifest(context.Background(), srv.URL, nil)
	if !errors.Is(err, ErrUnsupportedManifestVersion) {
		t.Fatalf("want ErrUnsupportedManifestVersion, got %v", err)
	}
}

func TestFetchManifest_RejectsEmptyPlatforms(t *testing.T) {
	k := useTestKey(t)
	body := `{"version":1,"rune_mcp_version":"v0.1.0","runed_version":"v0.1.0","platforms":{}}`
	srv := httptest.NewServer(signedHandler(t, k, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(body))
	})))
	defer srv.Close()

	_, err := FetchManifest(context.Background(), srv.URL, nil)
	if err == nil || !strings.Contains(err.Error(), "platforms is empty") {
		t.Errorf("want empty-platforms error, got %v", err)
	}
}

// Unknown fields must be tolerated: deployed binaries poll the shared
// "latest" channel, whose manifest gains fields over time.
func TestFetchManifest_ToleratesUnknownFields(t *testing.T) {
	k := useTestKey(t)
	srv := httptest.NewServer(signedHandler(t, k, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(fullManifestJSON(`, "future_field": "ignored"`)))
	})))
	defer srv.Close()

	m, err := FetchManifest(context.Background(), srv.URL, nil)
	if err != nil {
		t.Fatalf("unknown fields must not fail the parse: %v", err)
	}
	if m.RuneMCPVersion != "v0.1.0" {
		t.Errorf("known fields must still decode: %+v", m)
	}
}

func TestFetchManifest_HTTPError(t *testing.T) {
	k := useTestKey(t)
	fastRetry(t)
	srv := httptest.NewServer(signedHandler(t, k, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "not found", http.StatusNotFound)
	})))
	defer srv.Close()

	_, err := FetchManifest(context.Background(), srv.URL, nil)
	if err == nil || !strings.Contains(err.Error(), "404") {
		t.Errorf("want HTTP 404, got %v", err)
	}
}

// TestFetchManifest_RetriesTransient verifies a transient 5xx (e.g. a
// GitHub CDN 504) is retried and the fetch ultimately succeeds.
func TestFetchManifest_RetriesTransient(t *testing.T) {
	k := useTestKey(t)
	fastRetry(t)
	var attempts int
	body := []byte(fullManifestJSON(""))
	sig := signBytes(t, k, body)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, ".sig") {
			_, _ = w.Write(sig)
			return
		}
		attempts++
		if attempts < 3 {
			http.Error(w, "gateway timeout", http.StatusGatewayTimeout)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(body)
	}))
	defer srv.Close()

	m, err := FetchManifest(context.Background(), srv.URL, nil)
	if err != nil {
		t.Fatalf("FetchManifest after transient 504s: %v", err)
	}
	if m.Version != 1 {
		t.Errorf("Version = %d, want 1", m.Version)
	}
	if attempts != 3 {
		t.Errorf("attempts = %d, want 3 (two 504s then success)", attempts)
	}
}

func TestArtifactsForCurrentPlatform_NotFound(t *testing.T) {
	m := &Manifest{
		Version: 1,
		Platforms: map[string]PlatformArtifacts{
			"linux-mips": {
				Runed:   ArtifactSpec{URL: "u", SHA256: "s"},
				RuneMCP: ArtifactSpec{URL: "u", SHA256: "s"},
			},
		},
	}
	_, err := m.ArtifactsForCurrentPlatform()
	if !errors.Is(err, ErrNoArtifactForPlatform) {
		t.Errorf("want ErrNoArtifactForPlatform, got %v", err)
	}
}

func TestArtifactsForCurrentPlatform_IncompleteArtifact(t *testing.T) {
	m := &Manifest{
		Version: 1,
		Platforms: map[string]PlatformArtifacts{
			PlatformTuple(): {
				Runed:   ArtifactSpec{URL: "u", SHA256: "s"},
				RuneMCP: ArtifactSpec{URL: "u", SHA256: ""}, // missing sha256
			},
		},
	}

	_, err := m.ArtifactsForCurrentPlatform()
	if err == nil || !strings.Contains(err.Error(), "rune_mcp") {
		t.Errorf("want missing-artifact error for rune_mcp, got %v", err)
	}
}

// manifestServer serves body at every path and sig (when non-nil) at every
// "*.sig" path; a nil sig answers 404 like a release without a signature.
func manifestServer(t *testing.T, body, sig []byte) (*httptest.Server, *[]string) {
	t.Helper()
	var paths []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		paths = append(paths, r.URL.Path)
		if strings.HasSuffix(r.URL.Path, ".sig") {
			if sig == nil {
				http.NotFound(w, r)
				return
			}
			_, _ = w.Write(sig)
			return
		}
		_, _ = w.Write(body)
	}))
	t.Cleanup(srv.Close)
	return srv, &paths
}

func captureUnsignedWarnings(t *testing.T) *bytes.Buffer {
	t.Helper()
	var buf bytes.Buffer
	orig := unsignedWarnOut
	unsignedWarnOut = &buf
	t.Cleanup(func() { unsignedWarnOut = orig })
	return &buf
}

func TestFetchManifest_FetchesSigNextToManifest(t *testing.T) {
	k := useTestKey(t)
	body := []byte(fullManifestJSON(""))
	srv, paths := manifestServer(t, body, signBytes(t, k, body))

	if _, err := FetchManifest(context.Background(), srv.URL+"/releases/download/v1.2.3/manifest.json", nil); err != nil {
		t.Fatalf("FetchManifest: %v", err)
	}
	want := []string{"/releases/download/v1.2.3/manifest.json", "/releases/download/v1.2.3/manifest.json.sig"}
	if strings.Join(*paths, ",") != strings.Join(want, ",") {
		t.Errorf("requests = %v, want %v", *paths, want)
	}
}

func TestFetchManifest_MissingSignatureFails(t *testing.T) {
	useTestKey(t)
	fastRetry(t)
	t.Setenv(envAllowUnsigned, "")
	srv, _ := manifestServer(t, []byte(fullManifestJSON("")), nil)

	_, err := FetchManifest(context.Background(), srv.URL+"/manifest.json", nil)
	if !errors.Is(err, ErrSignatureMissing) {
		t.Fatalf("want ErrSignatureMissing, got %v", err)
	}
	if !strings.Contains(err.Error(), srv.URL+"/manifest.json.sig") {
		t.Errorf("error should name the signature URL: %v", err)
	}
}

func TestFetchManifest_MissingSignatureAllowedByEnv(t *testing.T) {
	useTestKey(t)
	fastRetry(t)
	t.Setenv(envAllowUnsigned, "1")
	warn := captureUnsignedWarnings(t)
	srv, _ := manifestServer(t, []byte(fullManifestJSON("")), nil)

	m, err := FetchManifest(context.Background(), srv.URL+"/manifest.json", nil)
	if err != nil {
		t.Fatalf("RUNE_ALLOW_UNSIGNED=1 with no signature should proceed: %v", err)
	}
	if m.Version != 1 {
		t.Errorf("Version = %d", m.Version)
	}
	if !strings.Contains(warn.String(), "WARNING") || !strings.Contains(warn.String(), envAllowUnsigned) {
		t.Errorf("want an unsigned-manifest warning, got %q", warn.String())
	}
}

func TestFetchManifest_WrongKeyFailsEvenWithEnv(t *testing.T) {
	useTestKey(t)
	t.Setenv(envAllowUnsigned, "1")
	body := []byte(fullManifestJSON(""))
	srv, _ := manifestServer(t, body, signBytes(t, newTestKey(t), body))

	_, err := FetchManifest(context.Background(), srv.URL+"/manifest.json", nil)
	if !errors.Is(err, ErrSignatureMismatch) {
		t.Fatalf("want ErrSignatureMismatch, got %v", err)
	}
	if !strings.Contains(err.Error(), srv.URL+"/manifest.json") {
		t.Errorf("error should name the manifest URL: %v", err)
	}
}

func TestFetchManifest_TamperedBodyFails(t *testing.T) {
	k := useTestKey(t)
	signed := []byte(fullManifestJSON(""))
	tampered := []byte(strings.Replace(fullManifestJSON(""), `"sha256": "aaa"`, `"sha256": "bbb"`, 1))
	srv, _ := manifestServer(t, tampered, signBytes(t, k, signed))

	_, err := FetchManifest(context.Background(), srv.URL+"/manifest.json", nil)
	if !errors.Is(err, ErrSignatureMismatch) {
		t.Fatalf("want ErrSignatureMismatch, got %v", err)
	}
}

func TestFetchManifest_ZeroKeysFails(t *testing.T) {
	t.Cleanup(UseReleaseKeysForTest())
	body := []byte(fullManifestJSON(""))
	srv, _ := manifestServer(t, body, signBytes(t, newTestKey(t), body))

	_, err := FetchManifest(context.Background(), srv.URL+"/manifest.json", nil)
	if !errors.Is(err, ErrNoReleaseKeys) {
		t.Fatalf("want ErrNoReleaseKeys, got %v", err)
	}
}

func TestFetchManifest_RejectsPlainHTTPRemote(t *testing.T) {
	useTestKey(t)
	t.Setenv(envAllowUnsigned, "1") // the escape hatch does not cover http
	for _, u := range []string{"http://example.com/manifest.json", "file:///tmp/manifest.json"} {
		_, err := FetchManifest(context.Background(), u, nil)
		if !errors.Is(err, ErrInsecureManifestURL) {
			t.Errorf("%s: want ErrInsecureManifestURL, got %v", u, err)
		}
	}
}

// The check applies to the URL actually fetched, after RUNE_MANIFEST.
func TestFetchManifest_RejectsPlainHTTPFromEnv(t *testing.T) {
	useTestKey(t)
	t.Setenv(envManifest, "http://example.com/manifest.json")
	_, err := FetchManifest(context.Background(), "https://github.com/CryptoLabInc/rune/releases/latest/download/manifest.json", nil)
	if !errors.Is(err, ErrInsecureManifestURL) {
		t.Fatalf("want ErrInsecureManifestURL, got %v", err)
	}
}

func TestFetchManifest_RejectsRedirectToPlainHTTP(t *testing.T) {
	useTestKey(t)
	fastRetry(t)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "http://example.com/manifest.json", http.StatusFound)
	}))
	t.Cleanup(srv.Close)

	_, err := FetchManifest(context.Background(), srv.URL+"/manifest.json", nil)
	if !errors.Is(err, ErrInsecureManifestURL) {
		t.Fatalf("want ErrInsecureManifestURL, got %v", err)
	}
}
