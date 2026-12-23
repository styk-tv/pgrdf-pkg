package launcher

import (
	"reflect"
	"testing"
)

func TestPostgresArgsDefaultToPlainDataDirLaunch(t *testing.T) {
	args := PostgresArgs("/var/lib/postgresql/data", "")

	want := []string{
		"/usr/lib/postgresql/18/bin/postgres",
		"-D", "/var/lib/postgresql/data",
	}

	if !reflect.DeepEqual(args, want) {
		t.Fatalf("unexpected args: %#v", args)
	}
}

func TestPostgresArgsIncludeSharedPreloadLibrariesWhenRequested(t *testing.T) {
	args := PostgresArgs("/var/lib/postgresql/data", "pgrdf")

	want := []string{
		"/usr/lib/postgresql/18/bin/postgres",
		"-D", "/var/lib/postgresql/data",
		"-c", "shared_preload_libraries=pgrdf",
	}

	if !reflect.DeepEqual(args, want) {
		t.Fatalf("unexpected args: %#v", args)
	}
}
