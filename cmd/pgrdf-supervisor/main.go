// pgrdf-supervisor is the entry point of the pgrdf image. It starts
// PostgreSQL and the pgRDF console, as the user the container runs as, and
// ties their lifetimes together:
//
//   - asked to stop (SIGTERM or SIGINT): both are stopped cleanly; exit 0.
//   - one of them ends by itself: by default the other is stopped and the
//     container ends with a non-zero status. With SUPERVISOR_ON_EXIT=restart
//     the one that ended is started again instead.
//
// It never runs as root and never changes user.
package main

import (
	"errors"
	"log"
	"os"
	"os/exec"
	"os/signal"
	"syscall"
	"time"

	"github.com/styk-tv/pgrdf-pkg/internal/supervisor"
)

const (
	// How long after a program ended it is started again (restart only).
	restartDelay = 5 * time.Second
	// How long a program has to stop after its stop signal before it is killed.
	stopTimeout = 60 * time.Second
)

func main() {
	logger := log.New(os.Stderr, "pgrdf-supervisor: ", 0)
	if os.Geteuid() == 0 {
		logger.Print("refusing to run as root. This image runs as uid 999; do not start it with --user 0.")
		os.Exit(1)
	}
	policy, err := supervisor.ParseOnExit(os.Getenv(supervisor.OnExitVar))
	if err != nil {
		logger.Print(err)
		os.Exit(1)
	}
	signals := make(chan os.Signal, 2)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM)
	r := &runner{
		programs:     supervisor.Programs(os.Args[1:]),
		policy:       policy,
		start:        realStarter,
		logger:       logger,
		signals:      signals,
		restartDelay: restartDelay,
		stopTimeout:  stopTimeout,
	}
	os.Exit(r.run())
}

// starter spawns a Program's process. Tests inject their own.
type starter func(p supervisor.Program) (*exec.Cmd, error)

// realStarter starts the program with the supervisor's environment and
// output, and in a process group of its own: a signal sent to the container's
// foreground (Ctrl-C under `docker run -it`) then reaches the supervisor
// only, which stops both programs in order.
func realStarter(p supervisor.Program) (*exec.Cmd, error) {
	cmd := exec.Command(p.Path, p.Args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.Stdin = nil
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	return cmd, nil
}

type ended struct {
	index int
	cmd   *exec.Cmd
	err   error
}

type runner struct {
	programs     []supervisor.Program
	policy       supervisor.Policy
	start        starter
	logger       *log.Logger
	signals      <-chan os.Signal
	restartDelay time.Duration
	stopTimeout  time.Duration
}

// run starts every program and returns the container's exit status: 0 only
// when it was asked to stop.
func (r *runner) run() int {
	current := make([]*exec.Cmd, len(r.programs)) // nil while a program is not running
	exits := make(chan ended, len(r.programs))
	restarts := make(chan int, len(r.programs))

	startOne := func(i int) error {
		cmd, err := r.start(r.programs[i])
		if err != nil {
			return err
		}
		current[i] = cmd
		go func() { exits <- ended{index: i, cmd: cmd, err: cmd.Wait()} }()
		return nil
	}

	for i := range r.programs {
		if err := startOne(i); err != nil {
			r.logger.Printf("cannot start %s: %v", r.programs[i].Name, err)
			r.stopAll(current, exits)
			return 1
		}
	}

	for {
		select {
		case sig := <-r.signals:
			r.logger.Printf("received %s: stopping PostgreSQL and the console", sig)
			r.stopAll(current, exits)
			return 0

		case e := <-exits:
			if current[e.index] != e.cmd {
				continue
			}
			current[e.index] = nil
			name := r.programs[e.index].Name
			if r.policy == supervisor.Restart {
				i := e.index
				r.logger.Printf("%s ended (%s). %s=restart: starting it again in %s.", name, describe(e.err), supervisor.OnExitVar, r.restartDelay)
				time.AfterFunc(r.restartDelay, func() { restarts <- i })
				continue
			}
			r.logger.Printf("%s ended (%s). Stopping the container. (%s=restart would start it again instead.)", name, describe(e.err), supervisor.OnExitVar)
			r.stopAll(current, exits)
			if code := exitStatus(e.err); code != 0 {
				return code
			}
			// It ended with status 0, but nobody asked it to: still a failure
			// of the container, whose job is both programs running.
			return 1

		case i := <-restarts:
			if err := startOne(i); err != nil {
				r.logger.Printf("cannot start %s: %v. Trying again in %s.", r.programs[i].Name, err, r.restartDelay)
				time.AfterFunc(r.restartDelay, func() { restarts <- i })
			}
		}
	}
}

// stopAll sends every running program its stop signal and waits for all of
// them. One that has not ended after stopTimeout is killed, with its group.
func (r *runner) stopAll(current []*exec.Cmd, exits <-chan ended) {
	running := 0
	for i, cmd := range current {
		if cmd == nil {
			continue
		}
		running++
		if err := cmd.Process.Signal(r.programs[i].StopSignal); err != nil && !errors.Is(err, os.ErrProcessDone) {
			r.logger.Printf("cannot signal %s: %v", r.programs[i].Name, err)
		}
	}
	deadline := time.After(r.stopTimeout)
	for running > 0 {
		select {
		case e := <-exits:
			if current[e.index] == e.cmd {
				current[e.index] = nil
				running--
			}
		case <-deadline:
			for i, cmd := range current {
				if cmd == nil {
					continue
				}
				r.logger.Printf("%s did not stop within %s: killing it", r.programs[i].Name, r.stopTimeout)
				if err := syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL); err != nil && !errors.Is(err, syscall.ESRCH) {
					_ = cmd.Process.Kill()
				}
			}
			deadline = nil // waits on for the exits only
		}
	}
}

// describe says how a program ended, in the words of its wait status.
func describe(err error) string {
	if err == nil {
		return "exit status 0"
	}
	return err.Error()
}

// exitStatus turns a program's end into an exit status: its own, or
// 128 + the signal that killed it.
func exitStatus(err error) int {
	if err == nil {
		return 0
	}
	var exitErr *exec.ExitError
	if !errors.As(err, &exitErr) {
		return 1
	}
	status, ok := exitErr.Sys().(syscall.WaitStatus)
	if !ok {
		return 1
	}
	if status.Exited() {
		return status.ExitStatus()
	}
	if status.Signaled() {
		return 128 + int(status.Signal())
	}
	return 1
}
