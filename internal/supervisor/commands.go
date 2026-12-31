// Package supervisor names what the pgrdf image runs side by side, and what
// happens when one of the two ends.
package supervisor

import (
	"fmt"
	"syscall"
)

// Program is one process the supervisor starts and watches.
type Program struct {
	Name string
	Path string
	Args []string
	// StopSignal asks the program to stop cleanly.
	StopSignal syscall.Signal
}

const (
	PostgresPath = "/usr/lib/postgresql/18/bin/postgres"
	ConsolePath  = "/usr/local/bin/pgrdf-console"
)

// Programs returns what the pgrdf image runs: PostgreSQL and the pgRDF
// console, both as the user the container runs as.
//
// postgresArgs are the arguments given to the container; they go to postgres
// unchanged, so `docker run <image> -c max_connections=200` means what it
// means for PostgreSQL. The database and its settings are already in the
// image, so there is nothing to prepare first.
//
// PostgreSQL is stopped with SIGINT, its "fast shutdown": sessions are ended
// and the server stops cleanly without waiting for clients. The console is
// started at once, not after PostgreSQL is ready: it serves while the
// database is still starting and connects when it can.
func Programs(postgresArgs []string) []Program {
	return []Program{
		{Name: "postgres", Path: PostgresPath, Args: postgresArgs, StopSignal: syscall.SIGINT},
		{Name: "console", Path: ConsolePath, StopSignal: syscall.SIGTERM},
	}
}

// OnExitVar is the environment variable that chooses the Policy.
const OnExitVar = "SUPERVISOR_ON_EXIT"

// Policy is what the supervisor does when a program ends without having been
// asked to.
type Policy int

const (
	// Stop: the other program is stopped and the container ends, with a
	// non-zero status. Nothing is hidden: whatever watches the container
	// (docker's restart policy, an orchestrator, a person) sees it.
	Stop Policy = iota
	// Restart: the program that ended is started again; the container stays.
	Restart
)

// ParseOnExit reads the value of OnExitVar. Unset or empty means Stop. A
// value that is neither is an error, so a mistyped setting stops the start
// instead of silently meaning the default.
func ParseOnExit(value string) (Policy, error) {
	switch value {
	case "", "stop":
		return Stop, nil
	case "restart":
		return Restart, nil
	}
	return Stop, fmt.Errorf("%s is %q: it must be stop (when PostgreSQL or the console ends, the container stops) or restart (the one that ended is started again)", OnExitVar, value)
}
