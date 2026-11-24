//go:build !embedcore

package core

// Embedded is the core compiled into this executable: none, in a build
// without the embedcore tag, which downloads its core (Load).
func Embedded() ([]byte, bool, error) {
	return nil, false, nil
}
