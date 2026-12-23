package launcher

import (
	"fmt"
	"strings"
)

// DefaultHostAuthMethod is what an unset POSTGRES_HOST_AUTH_METHOD means: a
// password is required from every address outside the container.
const DefaultHostAuthMethod = "scram-sha-256"

// RemoteHBALine returns the pg_hba.conf line the launcher appends at first
// initdb for clients that are NOT on the container's own loopback. (initdb
// already wrote the loopback and unix-socket lines; pg_hba is first-match, so
// they stay ahead of this one.)
//
//	""  or "scram-sha-256"   host all all all scram-sha-256  a password is required
//	"reject"                 host all all all reject         inside the container only
//	"trust"                  host all all all trust          anyone who reaches the port
//
// Any other value is an error. It must never fall back to trust: a typo would
// then open the database to every address that can reach the port.
func RemoteHBALine(method string) (string, error) {
	if method == "" {
		method = DefaultHostAuthMethod
	}
	switch method {
	case "scram-sha-256", "reject", "trust":
		return "host all all all " + method + "\n", nil
	default:
		return "", fmt.Errorf("POSTGRES_HOST_AUTH_METHOD must be scram-sha-256, reject or trust, got %q", method)
	}
}

// SuperuserPasswordSQL returns the statement that gives the postgres role a
// password at first start, or "" when none was supplied. Without a password
// the role cannot log in over a scram-sha-256 line at all, which is the
// intended default: reachable from inside the container, closed from outside.
//
// The password is refused if it holds a line break. The statement is piped
// through `postgres --single`, which ends a command at every newline, so a
// line break would cut the password short and run the remainder as SQL.
func SuperuserPasswordSQL(password string) (string, error) {
	if password == "" {
		return "", nil
	}
	if strings.ContainsAny(password, "\n\r") {
		return "", fmt.Errorf("POSTGRES_PASSWORD must not contain a line break")
	}
	quoted := strings.ReplaceAll(password, "'", "''")
	return fmt.Sprintf("ALTER ROLE postgres WITH PASSWORD '%s';\n", quoted), nil
}

// AccessSummary is the one line the launcher logs after first initdb, so the
// container's log says who can connect from outside it. The method has
// already been accepted by RemoteHBALine.
func AccessSummary(method string, passwordSet bool) string {
	if method == "" {
		method = DefaultHostAuthMethod
	}
	switch method {
	case "trust":
		return "network access: OPEN WITHOUT A PASSWORD to every address that can reach the port (POSTGRES_HOST_AUTH_METHOD=trust)"
	case "reject":
		return "network access: closed; PostgreSQL answers inside the container only (POSTGRES_HOST_AUTH_METHOD=reject)"
	}
	if passwordSet {
		return "network access: a password is required (scram-sha-256); the postgres role has the one supplied in POSTGRES_PASSWORD"
	}
	return "network access: a password is required (scram-sha-256) and the postgres role has none, so nobody can log in from outside the container yet. Set one with: docker exec -it <container> psql -c \"ALTER ROLE postgres PASSWORD '...'\" (or start a new data directory with POSTGRES_PASSWORD set)"
}
