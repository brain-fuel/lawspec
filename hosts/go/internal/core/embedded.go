//go:build embedcore

package core

import _ "embed"

// embeddedCore is the core compiled into the executable by
// tools/build-go-host.sh, which copies npm/host-core.wasm to
// embedded/host-core.wasm before building with -tags embedcore.
//
//go:embed embedded/host-core.wasm
var embeddedCore []byte

// Embedded is the core compiled into this executable, checked against the
// recorded SHA-256, and whether this build carries one.
func Embedded() ([]byte, bool, error) {
	return verifyEmbedded(embeddedCore, SHA256)
}
