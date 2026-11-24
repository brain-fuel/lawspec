package lawspec

import (
	"reflect"
	"testing"
)

func TestCanonForCoreConvertsPathsOnWindowsOnly(t *testing.T) {
	canon := map[string]any{"found": map[string]any{
		"os":       "windows",
		"explicit": `C:\canon`,
		"node":     map[string]string{"path": `C:\Program Files\nodejs\node.exe`, "version": "v22.1.0"},
		"ricestax": map[string]any{"download": map[string]string{"cache": `C:\Users\me\AppData\Local\lawspec`}},
	}}
	got := canonForCore(canon, "windows")
	want := map[string]any{"found": map[string]any{
		"os":       "windows",
		"explicit": "/C:/canon",
		"node":     map[string]string{"path": "/C:/Program Files/nodejs/node.exe", "version": "v22.1.0"},
		"ricestax": map[string]any{"download": map[string]string{"cache": "/C:/Users/me/AppData/Local/lawspec"}},
	}}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v", got)
	}
	if !reflect.DeepEqual(canonForCore(canon, "linux"), canon) {
		t.Errorf("linux changed the paths")
	}
}
