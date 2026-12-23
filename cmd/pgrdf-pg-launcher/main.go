// pgrdf-pg-launcher prepares the data directory on first start and then
// becomes PostgreSQL. It is the entrypoint of the pgrdf-core image, and the
// program the supervisor starts for PostgreSQL in the pgrdf image.
package main

import (
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/styk-tv/pgrdf-pkg/internal/launcher"
)

const (
	pgMajor     = "18"
	postgresUID = 999
	postgresGID = 999
)

func main() {
	log.SetPrefix("pgrdf-pg-launcher: ")
	log.SetFlags(0)

	pgData := getenv("PGDATA", "/var/lib/postgresql/data")
	socketDir := "/var/run/postgresql"

	must(os.MkdirAll(filepath.Dir(pgData), 0o755))
	must(os.MkdirAll(pgData, 0o700))
	must(os.MkdirAll(socketDir, 0o775))
	must(os.Chmod(pgData, 0o700))
	must(os.Chmod(socketDir, 0o775))

	stat, err := os.Stat(pgData)
	must(err)
	sysStat, ok := stat.Sys().(*syscall.Stat_t)
	if !ok {
		log.Fatal("pgdata stat did not expose unix ownership")
	}

	// PostgreSQL runs as uid 999. When the data directory is a bind mount this
	// process may not be allowed to change its owner; it then runs PostgreSQL
	// as the mount's owner instead, and refuses outright if that owner is root.
	runUID, runGID, err := launcher.SelectIdentity(
		postgresUID,
		postgresGID,
		int(sysStat.Uid),
		int(sysStat.Gid),
		os.Chown(pgData, postgresUID, postgresGID),
	)
	must(err)
	must(os.Chown(socketDir, runUID, runGID))
	must(launcher.EnsureIdentityFiles("/etc/passwd", "/etc/group", runUID, runGID))

	preload := os.Getenv("PGRDF_PKG_SHARED_PRELOAD_LIBRARIES")

	if _, err := os.Stat(filepath.Join(pgData, "PG_VERSION")); os.IsNotExist(err) {
		// Settings consulted only at first start are checked BEFORE initdb. A
		// bad value found after it would leave an initialised data directory
		// behind, and the next start (PG_VERSION present) would skip this whole
		// branch and run a database that was never given its access rules.
		//
		// POSTGRES_HOST_AUTH_METHOD: how clients that are not on the
		// container's own loopback authenticate (scram-sha-256 | reject |
		// trust). Unset means scram-sha-256.
		method := os.Getenv("POSTGRES_HOST_AUTH_METHOD")
		remoteHBA, err := launcher.RemoteHBALine(method)
		if err != nil {
			log.Fatalf("refusing to initialise: %v", err)
		}
		// POSTGRES_PASSWORD: a password for the postgres role, set once at
		// first start. Never baked into an image; changing it later has no
		// effect on an initialised data directory (ALTER ROLE it yourself).
		password := os.Getenv("POSTGRES_PASSWORD")
		superuserSQL, err := launcher.SuperuserPasswordSQL(password)
		if err != nil {
			log.Fatalf("refusing to initialise: %v", err)
		}

		runAsPostgres(
			runUID,
			runGID,
			os.Stdin,
			bin("initdb"),
			"-D", pgData,
			"--username=postgres",
			"--auth=trust",
			"--locale=C",
			"--encoding=UTF8",
		)
		appendFile(filepath.Join(pgData, "postgresql.conf"), "listen_addresses='*'\nunix_socket_directories='/var/run/postgresql'\n")
		// initdb already wrote the unix-socket and loopback lines (trust).
		// pg_hba is first-match, so they stay ahead of this one.
		appendFile(filepath.Join(pgData, "pg_hba.conf"), remoteHBA)

		// PGRDF_PKG_INITDB_SQL_FILE: the image's first-start SQL (CREATE
		// EXTENSION pgrdf, and in the pgrdf image the console's role), piped
		// through PostgreSQL's single-user mode before the server starts.
		sqlStr := ""
		if sqlFile := os.Getenv("PGRDF_PKG_INITDB_SQL_FILE"); sqlFile != "" {
			sql, err := os.ReadFile(sqlFile)
			if err != nil {
				log.Fatalf("PGRDF_PKG_INITDB_SQL_FILE %q: %v", sqlFile, err)
			}
			sqlStr = string(sql)
		}
		if superuserSQL != "" {
			// After the image's own SQL, so that script cannot undo it.
			if sqlStr != "" && !strings.HasSuffix(sqlStr, "\n") {
				sqlStr += "\n"
			}
			sqlStr += superuserSQL
		}
		if sqlStr != "" {
			// The same preload as the server: pgRDF must be loaded for
			// CREATE EXTENSION to succeed.
			singleArgs := []string{"--single", "-D", pgData}
			if preload != "" {
				singleArgs = append(singleArgs, "-c", "shared_preload_libraries="+preload)
			}
			singleArgs = append(singleArgs, "postgres")
			runAsPostgres(runUID, runGID, strings.NewReader(sqlStr), bin("postgres"), singleArgs...)
		}
		log.Println(launcher.AccessSummary(method, password != ""))
	}

	args := launcher.PostgresArgs(pgData, preload)
	dropPrivilegesAndExec(runUID, runGID, args[0], args[1:]...)
}

func bin(name string) string {
	return filepath.Join("/usr/lib/postgresql", pgMajor, "bin", name)
}

// runAsPostgres runs a PostgreSQL program to completion as the given user,
// reading from stdin.
func runAsPostgres(uid int, gid int, stdin io.Reader, name string, args ...string) {
	cmd := exec.Command(name, args...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.Stdin = stdin
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Credential: &syscall.Credential{
			Uid: uint32(uid),
			Gid: uint32(gid),
		},
	}
	if err := cmd.Run(); err != nil {
		log.Fatalf("%s failed: %v", name, err)
	}
}

func dropPrivilegesAndExec(uid int, gid int, name string, args ...string) {
	must(syscall.Setgroups([]int{gid}))
	must(syscall.Setgid(gid))
	must(syscall.Setuid(uid))
	must(syscall.Exec(name, append([]string{name}, args...), os.Environ()))
}

func appendFile(path string, contents string) {
	file, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		log.Fatal(err)
	}
	defer file.Close()

	if _, err := fmt.Fprint(file, contents); err != nil {
		log.Fatal(err)
	}
}

func getenv(key string, fallback string) string {
	if value := os.Getenv(key); value != "" {
		return value
	}
	return fallback
}

func must(err error) {
	if err != nil {
		log.Fatal(err)
	}
}
