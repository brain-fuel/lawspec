package core

import (
	"strings"
	"testing"
)

// An embedded core whose SHA-256 matches the recorded digest is returned
// as it is, and reported as embedded.
// ref:REQ-go-host ref:DEC-go-core-download
func TestVerifyEmbeddedAcceptsTheRecordedCore(t *testing.T) {
	wasm := []byte("a core")
	got, embedded, err := verifyEmbedded(wasm, digest(wasm))
	if err != nil || !embedded || string(got) != "a core" {
		t.Fatalf("got %q, %v, %v", got, embedded, err)
	}
}

// An embedded core that does not match the recorded digest is refused, and
// the error names SHA-256 and `build-go-host.sh` so the reader knows how to
// rebuild the host.
// ref:REQ-go-host ref:DEC-go-core-download
func TestVerifyEmbeddedRefusesAnotherCore(t *testing.T) {
	got, embedded, err := verifyEmbedded([]byte("another core"), digest([]byte("a core")))
	if err == nil || !embedded || got != nil {
		t.Fatalf("got %q, %v, %v", got, embedded, err)
	}
	if !strings.Contains(err.Error(), "SHA-256") || !strings.Contains(err.Error(), "build-go-host.sh") {
		t.Errorf("the message does not say what to do: %v", err)
	}
}
