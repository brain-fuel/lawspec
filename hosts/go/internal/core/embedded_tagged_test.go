//go:build embedcore

package core

import (
	"bytes"
	"context"
	"testing"
)

// With the embedcore tag the executable carries the recorded core and
// needs neither a cache nor the network.
// ref:REQ-go-host ref:DEC-go-core-download
func TestEmbeddedCoreIsTheRecordedOne(t *testing.T) {
	wasm, embedded, err := Embedded()
	if err != nil || !embedded {
		t.Fatalf("%v, %v", embedded, err)
	}
	if digest(wasm) != SHA256 {
		t.Fatalf("digest %s", digest(wasm))
	}
	loaded, err := Load(context.Background(), Source{})
	if err != nil || !bytes.Equal(loaded, wasm) {
		t.Fatalf("Load: %v", err)
	}
}
