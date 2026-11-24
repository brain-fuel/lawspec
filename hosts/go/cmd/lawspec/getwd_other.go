//go:build !unix

package main

import "os"

// workingDirectory is the process's working directory. On Windows it is the
// native path (C:\Users\me\project); the host presents it to the core in
// the core's form (lawspec.Main).
func workingDirectory() (string, error) {
	return os.Getwd()
}
