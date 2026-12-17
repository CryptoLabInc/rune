// Package rune holds files at the repository root that Go code embeds.
package rune

import _ "embed"

// ReleaseKeysPEM is the content of release-keys.pem: the public keys that
// release signatures are checked against.
//
//go:embed release-keys.pem
var ReleaseKeysPEM []byte
