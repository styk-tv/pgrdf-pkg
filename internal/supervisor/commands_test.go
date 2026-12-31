package supervisor

import (
	"reflect"
	"strings"
	"syscall"
	"testing"
)

func TestPrograms(t *testing.T) {
	args := []string{"-c", "max_connections=200"}
	got := Programs(args)
	want := []Program{
		{Name: "postgres", Path: "/usr/lib/postgresql/18/bin/postgres", Args: args, StopSignal: syscall.SIGINT},
		{Name: "console", Path: "/usr/local/bin/pgrdf-console", StopSignal: syscall.SIGTERM},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("Programs() = %#v, want %#v", got, want)
	}
}

func TestPrograms_NoArguments(t *testing.T) {
	got := Programs(nil)
	if len(got[0].Args) != 0 {
		t.Fatalf("postgres got arguments nobody gave: %v", got[0].Args)
	}
	if len(got[1].Args) != 0 {
		t.Fatalf("the console got arguments: %v", got[1].Args)
	}
}

func TestParseOnExit(t *testing.T) {
	for value, want := range map[string]Policy{"": Stop, "stop": Stop, "restart": Restart} {
		got, err := ParseOnExit(value)
		if err != nil || got != want {
			t.Errorf("ParseOnExit(%q) = %v, %v; want %v, nil", value, got, err, want)
		}
	}
}

func TestParseOnExit_RefusesAnythingElse(t *testing.T) {
	for _, value := range []string{"Stop", "RESTART", "always", "no", "0", " stop"} {
		_, err := ParseOnExit(value)
		if err == nil {
			t.Errorf("ParseOnExit(%q) was accepted", value)
			continue
		}
		if !strings.Contains(err.Error(), OnExitVar) {
			t.Errorf("the refusal of %q does not name %s: %v", value, OnExitVar, err)
		}
	}
}
