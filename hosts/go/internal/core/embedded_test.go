package core

import (
	"strings"
	"testing"
)

func TestVerifyEmbeddedAcceptsTheRecordedCore(t *testing.T) {
	wasm := []byte("a core")
	got, embedded, err := verifyEmbedded(wasm, digest(wasm))
	if err != nil || !embedded || string(got) != "a core" {
		t.Fatalf("got %q, %v, %v", got, embedded, err)
	}
}

func TestVerifyEmbeddedRefusesAnotherCore(t *testing.T) {
	got, embedded, err := verifyEmbedded([]byte("another core"), digest([]byte("a core")))
	if err == nil || !embedded || got != nil {
		t.Fatalf("got %q, %v, %v", got, embedded, err)
	}
	if !strings.Contains(err.Error(), "SHA-256") || !strings.Contains(err.Error(), "build-go-host.sh") {
		t.Errorf("the message does not say what to do: %v", err)
	}
}
