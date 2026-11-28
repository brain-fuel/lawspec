//go:build !embedcore

package core

import (
	"context"
	"testing"
)

// Without the embedcore tag the executable carries no core and downloads
// one, as it always has.
// ref:REQ-go-host ref:DEC-go-core-download
func TestNoEmbeddedCoreWithoutTheTag(t *testing.T) {
	wasm, embedded, err := Embedded()
	if wasm != nil || embedded || err != nil {
		t.Fatalf("got %d bytes, %v, %v", len(wasm), embedded, err)
	}
	// With no cache directory the download path is the one that answers.
	if _, err := Load(context.Background(), Source{}); err == nil {
		t.Fatal("Load found a core with no cache and no network")
	}
}
