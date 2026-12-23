package supervisor

import (
	"reflect"
	"testing"
)

// PostgreSQL plus the console, and nothing else. The console must not run as
// root, and must get its own HOME.
func TestPrograms(t *testing.T) {
	want := []Program{
		{Name: "postgres", Path: "/usr/local/bin/pgrdf-pg-launcher"},
		{
			Name: "console",
			Path: "/usr/local/bin/pgrdf-console",
			UID:  65532,
			GID:  65532,
			Env:  []string{"HOME=/home/nonroot"},
		},
	}

	programs := Programs()
	if !reflect.DeepEqual(programs, want) {
		t.Fatalf("Programs() = %#v, want %#v", programs, want)
	}
	for _, p := range programs {
		if p.Name == "console" && p.UID == 0 {
			t.Fatalf("the console must not run as root: %#v", p)
		}
	}
}
