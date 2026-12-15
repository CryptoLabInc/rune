package bootstrap

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"
)

const ManifestVersion = 1
const defaultManifestFetchTimeout = 30 * time.Second

// Example JSON:
//
//	{
//	  "version": 1,
//	  "rune_mcp_version": "v0.1.0",
//	  "runed_version":    "v0.1.0-alpha.1",
//	  "cli_version":      "v1.0.0",
//	  "platforms": {
//	    "linux-amd64": {
//	      "runed":    {"url": "...", "sha256": "...", "size": 8123456},
//	      "rune_mcp": {"url": "...", "sha256": "...", "size": 16234567},
//	      "rune_cli": {"url": "...", "sha256": "...", "size": 12345678}
//	    },
//	    "darwin-arm64": { ... }
//	  }
//	}

type Manifest struct {
	Version        int    `json:"version"`
	RuneMCPVersion string `json:"rune_mcp_version"`
	RunedVersion   string `json:"runed_version"`

	PluginVersion    string `json:"plugin_version,omitempty"`     // plugin package version; optional
	MinPluginVersion string `json:"min_plugin_version,omitempty"` // hard floor for `rune update`; optional
	CLIVersion       string `json:"cli_version,omitempty"`        // rune CLI release tag; optional

	Platforms map[string]PlatformArtifacts `json:"platforms"`
}

type PlatformArtifacts struct {
	Runed   ArtifactSpec `json:"runed"`    // ~/.runed/bin
	RuneMCP ArtifactSpec `json:"rune_mcp"` // ~/.rune/bin
	RuneCLI ArtifactSpec `json:"rune_cli"` // ~/.rune/bin/rune; optional
}

type ArtifactSpec struct {
	URL     string `json:"url"`
	SHA256  string `json:"sha256"`
	Size    int64  `json:"size,omitempty"`    // optional; used for progress UX and sanity check
	Extract string `json:"extract,omitempty"` // "" = raw binary, "tar.gz" = extract tarball
}

var (
	ErrUnsupportedManifestVersion = errors.New("manifest: unsupported version")
	ErrNoArtifactForPlatform      = errors.New("manifest: no artifacts for this platform")
)

// FetchManifest downloads the manifest and its detached signature
// ("<url>.sig") and verifies the signature before parsing anything.
// RUNE_MANIFEST, when set, replaces manifestURL and gets the same checks.
func FetchManifest(ctx context.Context, manifestURL string, logf func(string, ...any)) (*Manifest, error) {
	if v := os.Getenv(envManifest); v != "" {
		manifestURL = v
	}
	if manifestURL == "" {
		return nil, errors.New("manifest: no URL provided (default missing; set RUNE_MANIFEST?)")
	}
	if err := checkManifestURL(manifestURL); err != nil {
		return nil, err
	}
	sigLoc, err := sigURL(manifestURL)
	if err != nil {
		return nil, fmt.Errorf("manifest: %w", err)
	}

	// Only the network fetch is retried; a transient GitHub CDN 504 should
	// not abort install, but a parse/version error below is deterministic
	// and retrying it would just waste the backoff budget.
	var body []byte
	if err := withRetry(ctx, logf, "fetch manifest", func() error {
		var ferr error
		body, ferr = fetchManifestBody(ctx, manifestURL, maxManifestBody)
		return ferr
	}); err != nil {
		return nil, err
	}

	// A 404 on the signature is final (not retried): it means "unsigned".
	var sig []byte
	sigMissing := false
	if err := withRetry(ctx, logf, "fetch manifest signature", func() error {
		var ferr error
		sig, ferr = fetchManifestBody(ctx, sigLoc, maxSigBody)
		var se *httpStatusError
		if errors.As(ferr, &se) && se.code == http.StatusNotFound {
			sigMissing = true
			return nil
		}
		return ferr
	}); err != nil {
		return nil, err
	}

	if sigMissing {
		if !allowUnsigned() {
			return nil, fmt.Errorf("%w: %s (refusing an unsigned manifest)", ErrSignatureMissing, sigLoc)
		}
		_, _ = fmt.Fprintf(unsignedWarnOut, "rune: WARNING: %s=1: using UNSIGNED manifest %s (no %s)\n", envAllowUnsigned, manifestURL, sigLoc)
	} else if err := VerifyReleaseSignature(body, sig); err != nil {
		return nil, fmt.Errorf("manifest %s: %w", manifestURL, err)
	}

	// No-op for unknown fields on older binaries rather than block update
	var m Manifest
	if err := json.Unmarshal(body, &m); err != nil {
		return nil, fmt.Errorf("manifest: parse JSON: %w", err)
	}
	if m.Version != ManifestVersion {
		return nil, fmt.Errorf("%w: got %d, want %d", ErrUnsupportedManifestVersion, m.Version, ManifestVersion)
	}
	if len(m.Platforms) == 0 {
		return nil, errors.New("manifest: platforms is empty")
	}

	return &m, nil
}

const (
	maxManifestBody = 1 << 20 // multi-MB would be misconfiguration
	maxSigBody      = 4 << 10 // a P-384 DER signature is ~104 bytes
)

type httpStatusError struct {
	url  string
	code int
}

func (e *httpStatusError) Error() string {
	return fmt.Sprintf("manifest: GET %s: HTTP %d", e.url, e.code)
}

// Manifest fetches re-check every redirect hop, so an https URL cannot be
// bounced to plain http on a remote host.
var manifestHTTPClient = &http.Client{
	CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) >= 10 {
			return errors.New("stopped after 10 redirects")
		}
		return checkManifestURLParsed(req.URL)
	},
}

// fetchManifestBody performs a single GET and returns the raw body. It is
// the retryable unit wrapped by FetchManifest's withRetry.
func fetchManifestBody(ctx context.Context, manifestURL string, maxBody int64) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, defaultManifestFetchTimeout)
	defer cancel()

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, manifestURL, nil)
	if err != nil {
		return nil, fmt.Errorf("manifest: build request: %w", err)
	}

	resp, err := manifestHTTPClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("manifest: GET %s: %w", manifestURL, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, &httpStatusError{url: manifestURL, code: resp.StatusCode}
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxBody+1))
	if err != nil {
		return nil, fmt.Errorf("manifest: read body: %w", err)
	}
	if int64(len(body)) > maxBody {
		return nil, fmt.Errorf("manifest: body of %s exceeds %d bytes", manifestURL, maxBody)
	}

	return body, nil
}

func (m *Manifest) ArtifactsForCurrentPlatform() (PlatformArtifacts, error) {
	tuple := PlatformTuple()
	arts, ok := m.Platforms[tuple]
	if !ok {
		return PlatformArtifacts{}, fmt.Errorf("%w: %s", ErrNoArtifactForPlatform, tuple)
	}

	for _, pair := range []struct {
		name string
		spec ArtifactSpec
	}{
		{"runed", arts.Runed},
		{"rune_mcp", arts.RuneMCP},
	} {
		if pair.spec.URL == "" || pair.spec.SHA256 == "" {
			return PlatformArtifacts{}, fmt.Errorf("manifest: %s artifact for %s missing url or sha256", pair.name, tuple)
		}
	}

	return arts, nil
}
