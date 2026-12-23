package launcher

import (
	"strings"
	"testing"
)

// Unset means a password is required. It must never mean trust.
func TestRemoteHBALineDefaultsToScramWhenUnset(t *testing.T) {
	got, err := RemoteHBALine("")
	if err != nil {
		t.Fatalf("RemoteHBALine(\"\") returned error: %v", err)
	}
	if got != "host all all all scram-sha-256\n" {
		t.Fatalf("RemoteHBALine(\"\") = %q, want the scram-sha-256 catch-all", got)
	}
}

func TestRemoteHBALineNamedMethods(t *testing.T) {
	cases := map[string]string{
		"trust":         "host all all all trust\n",
		"scram-sha-256": "host all all all scram-sha-256\n",
		"reject":        "host all all all reject\n",
	}
	for method, want := range cases {
		got, err := RemoteHBALine(method)
		if err != nil {
			t.Fatalf("RemoteHBALine(%q) returned error: %v", method, err)
		}
		if got != want {
			t.Fatalf("RemoteHBALine(%q) = %q, want %q", method, got, want)
		}
	}
}

// A value that is not one of the three must stop the first start. Falling
// back to anything would turn a typo into a database with rules nobody chose.
func TestRemoteHBALineRefusesAnUnknownMethodNamingTheVariable(t *testing.T) {
	for _, method := range []string{"scram", "md5", "password", "TRUST", " trust", "trust\nhost all all all trust"} {
		got, err := RemoteHBALine(method)
		if err == nil {
			t.Fatalf("RemoteHBALine(%q) = %q, want an error", method, got)
		}
		if !strings.Contains(err.Error(), "POSTGRES_HOST_AUTH_METHOD") {
			t.Fatalf("the error must name the variable, got: %v", err)
		}
	}
}

func TestSuperuserPasswordSQLIsEmptyWhenNoPasswordIsGiven(t *testing.T) {
	got, err := SuperuserPasswordSQL("")
	if err != nil || got != "" {
		t.Fatalf("SuperuserPasswordSQL(\"\") = %q, %v; want no statement and no error", got, err)
	}
}

func TestSuperuserPasswordSQLQuotesThePassword(t *testing.T) {
	got, err := SuperuserPasswordSQL("it's a 'secret'")
	if err != nil {
		t.Fatalf("returned error: %v", err)
	}
	want := "ALTER ROLE postgres WITH PASSWORD 'it''s a ''secret''';\n"
	if got != want {
		t.Fatalf("SuperuserPasswordSQL = %q, want %q", got, want)
	}
}

// `postgres --single` ends a command at every newline, so a password holding
// one would be cut in two: the first half becomes the password and the rest
// runs as SQL.
func TestSuperuserPasswordSQLRefusesALineBreak(t *testing.T) {
	for _, pwd := range []string{"a\nb", "a\rb", "x'; \nDROP ROLE postgres; --"} {
		got, err := SuperuserPasswordSQL(pwd)
		if err == nil {
			t.Fatalf("SuperuserPasswordSQL(%q) = %q, want an error", pwd, got)
		}
		if !strings.Contains(err.Error(), "POSTGRES_PASSWORD") {
			t.Fatalf("the error must name the variable, got: %v", err)
		}
		if strings.Contains(err.Error(), pwd) {
			t.Fatalf("the error must not repeat the password: %v", err)
		}
	}
}

// The log line after first initdb must say, for each combination, whether
// anyone can log in from outside the container, and never print a password.
func TestAccessSummary(t *testing.T) {
	cases := []struct {
		method      string
		passwordSet bool
		mustSay     string
	}{
		{"", false, "nobody can log in from outside the container yet"},
		{"scram-sha-256", false, "nobody can log in from outside the container yet"},
		{"", true, "the postgres role has the one supplied in POSTGRES_PASSWORD"},
		{"scram-sha-256", true, "the postgres role has the one supplied in POSTGRES_PASSWORD"},
		{"reject", false, "inside the container only"},
		{"reject", true, "inside the container only"},
		{"trust", false, "OPEN WITHOUT A PASSWORD"},
		{"trust", true, "OPEN WITHOUT A PASSWORD"},
	}
	for _, c := range cases {
		got := AccessSummary(c.method, c.passwordSet)
		if !strings.Contains(got, c.mustSay) {
			t.Fatalf("AccessSummary(%q, %v) = %q, want it to say %q", c.method, c.passwordSet, got, c.mustSay)
		}
		if !strings.HasPrefix(got, "network access: ") {
			t.Fatalf("AccessSummary(%q, %v) = %q, want the 'network access: ' prefix", c.method, c.passwordSet, got)
		}
	}
}
