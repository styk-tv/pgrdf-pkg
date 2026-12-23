// Package supervisor names the programs the pgrdf image runs side by side.
package supervisor

// Program is one process the supervisor starts and watches.
type Program struct {
	Name string
	Path string
	Args []string
	// UID and GID the program runs as. Zero means "as the supervisor itself"
	// (root, PID 1). Any other value drops privileges before exec, so a
	// network-facing process never holds root.
	UID int
	GID int
	// Env holds KEY=VALUE entries added to the supervisor's own environment
	// for this program only.
	Env []string
}

// ConsoleUID is the uid and gid the pgRDF console runs as: the same
// unprivileged id its own published image uses.
const ConsoleUID = 65532

// Programs returns what the pgrdf image runs: PostgreSQL and the pgRDF
// console.
//
// PostgreSQL is started through the launcher, which starts as root only to
// prepare the data directory and then becomes the postgres user.
//
// The console is started at once, not after PostgreSQL is ready: it keeps
// serving while the database is still starting and connects when it can. It
// runs as an unprivileged user; only its HOME is set here, because HOME is
// the one setting that must differ from the rest of the container. Everything
// else it reads (PGRDF_*, CONSOLE_*, HOST, PORT) comes from the image's ENV,
// where `docker inspect` shows it.
func Programs() []Program {
	return []Program{
		{Name: "postgres", Path: "/usr/local/bin/pgrdf-pg-launcher"},
		{
			Name: "console",
			Path: "/usr/local/bin/pgrdf-console",
			UID:  ConsoleUID,
			GID:  ConsoleUID,
			Env:  []string{"HOME=/home/nonroot"},
		},
	}
}
