package main

import (
	"errors"
	"io"
	"log"
	"os"
	"os/exec"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/styk-tv/pgrdf-pkg/internal/supervisor"
)

// The tests run real processes: /bin/sh with a one-line script each.
func sh(script string) supervisor.Program {
	return supervisor.Program{Name: script, Path: "/bin/sh", Args: []string{"-c", script}, StopSignal: syscall.SIGTERM}
}

// counting is a starter that records how often each program was started and
// what is running now.
type counting struct {
	mu      sync.Mutex
	starts  map[string]int
	running map[string]*exec.Cmd
}

func newCounting() *counting {
	return &counting{starts: map[string]int{}, running: map[string]*exec.Cmd{}}
}

func (c *counting) start(p supervisor.Program) (*exec.Cmd, error) {
	cmd := exec.Command(p.Path, p.Args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	c.mu.Lock()
	c.starts[p.Name]++
	c.running[p.Name] = cmd
	c.mu.Unlock()
	return cmd, nil
}

func (c *counting) count(name string) int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.starts[name]
}

// alive reports whether the last process started under name still exists.
func (c *counting) alive(name string) bool {
	c.mu.Lock()
	cmd := c.running[name]
	c.mu.Unlock()
	return cmd != nil && syscall.Kill(cmd.Process.Pid, 0) == nil
}

func newRunner(policy supervisor.Policy, c *counting, signals chan os.Signal, programs ...supervisor.Program) *runner {
	return &runner{
		programs:     programs,
		policy:       policy,
		start:        c.start,
		logger:       log.New(io.Discard, "", 0),
		signals:      signals,
		restartDelay: 20 * time.Millisecond,
		stopTimeout:  5 * time.Second,
	}
}

// runFor runs the runner and fails the test if it has not returned in time.
func runFor(t *testing.T, r *runner, limit time.Duration) int {
	t.Helper()
	done := make(chan int, 1)
	go func() { done <- r.run() }()
	select {
	case code := <-done:
		return code
	case <-time.After(limit):
		t.Fatalf("the supervisor was still running after %s", limit)
		return -1
	}
}

func TestStop_AProgramFailing_StopsTheOtherAndReturnsItsStatus(t *testing.T) {
	c := newCounting()
	r := newRunner(supervisor.Stop, c, make(chan os.Signal), sh("sleep 30"), sh("exit 7"))
	if code := runFor(t, r, 10*time.Second); code != 7 {
		t.Fatalf("exit status %d, want 7 (the failed program's own)", code)
	}
	if c.alive("sleep 30") {
		t.Fatal("the other program was left running")
	}
	if c.count("exit 7") != 1 || c.count("sleep 30") != 1 {
		t.Fatalf("something was started again under stop: %v", c.starts)
	}
}

func TestStop_AProgramEndingWithZero_IsStillAFailure(t *testing.T) {
	c := newCounting()
	r := newRunner(supervisor.Stop, c, make(chan os.Signal), sh("sleep 30"), sh("exit 0"))
	if code := runFor(t, r, 10*time.Second); code != 1 {
		t.Fatalf("exit status %d, want 1: nobody asked the program to end", code)
	}
	if c.alive("sleep 30") {
		t.Fatal("the other program was left running")
	}
}

func TestStop_AProgramKilled_Returns128PlusTheSignal(t *testing.T) {
	c := newCounting()
	r := newRunner(supervisor.Stop, c, make(chan os.Signal), sh("sleep 30"), sh("kill -9 $$"))
	if code := runFor(t, r, 10*time.Second); code != 128+9 {
		t.Fatalf("exit status %d, want 137", code)
	}
}

func TestASignal_StopsBothAndReturnsZero(t *testing.T) {
	for _, policy := range []supervisor.Policy{supervisor.Stop, supervisor.Restart} {
		c := newCounting()
		signals := make(chan os.Signal, 1)
		r := newRunner(policy, c, signals, sh("sleep 30"), sh("sleep 31"))
		go func() {
			time.Sleep(200 * time.Millisecond)
			signals <- syscall.SIGTERM
		}()
		if code := runFor(t, r, 10*time.Second); code != 0 {
			t.Fatalf("policy %v: exit status %d after a stop request, want 0", policy, code)
		}
		if c.alive("sleep 30") || c.alive("sleep 31") {
			t.Fatalf("policy %v: a program was left running after a stop request", policy)
		}
	}
}

func TestRestart_TheProgramThatEndedIsStartedAgain_TheOtherIsLeftAlone(t *testing.T) {
	c := newCounting()
	signals := make(chan os.Signal, 1)
	r := newRunner(supervisor.Restart, c, signals, sh("sleep 30"), sh("exit 3"))
	done := make(chan int, 1)
	go func() { done <- r.run() }()

	deadline := time.Now().Add(10 * time.Second)
	for c.count("exit 3") < 3 {
		if time.Now().After(deadline) {
			t.Fatalf("the failing program was started %d times, want at least 3", c.count("exit 3"))
		}
		select {
		case code := <-done:
			t.Fatalf("the supervisor ended (%d) under restart", code)
		case <-time.After(10 * time.Millisecond):
		}
	}
	if c.count("sleep 30") != 1 {
		t.Fatalf("the healthy program was started %d times, want 1", c.count("sleep 30"))
	}
	if !c.alive("sleep 30") {
		t.Fatal("the healthy program is not running")
	}
	signals <- syscall.SIGTERM
	select {
	case code := <-done:
		if code != 0 {
			t.Fatalf("exit status %d after a stop request, want 0", code)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the supervisor did not stop on request")
	}
	if c.alive("sleep 30") {
		t.Fatal("a program was left running after a stop request")
	}
}

func TestAProgramThatCannotBeStarted_StopsWhatWasStartedAndReturnsOne(t *testing.T) {
	c := newCounting()
	missing := supervisor.Program{Name: "missing", Path: "/nonexistent/program", StopSignal: syscall.SIGTERM}
	r := newRunner(supervisor.Stop, c, make(chan os.Signal), sh("sleep 30"), missing)
	if code := runFor(t, r, 10*time.Second); code != 1 {
		t.Fatalf("exit status %d, want 1", code)
	}
	if c.alive("sleep 30") {
		t.Fatal("the program that had started was left running")
	}
}

func TestAProgramIgnoringItsStopSignal_IsKilledAfterTheTimeout(t *testing.T) {
	c := newCounting()
	signals := make(chan os.Signal, 1)
	r := newRunner(supervisor.Stop, c, signals, sh("trap '' TERM; sleep 30 & wait"))
	r.stopTimeout = 300 * time.Millisecond
	go func() {
		time.Sleep(200 * time.Millisecond)
		signals <- syscall.SIGTERM
	}()
	if code := runFor(t, r, 10*time.Second); code != 0 {
		t.Fatalf("exit status %d after a stop request, want 0", code)
	}
}

func TestEachProgramGetsItsOwnStopSignal(t *testing.T) {
	c := newCounting()
	signals := make(chan os.Signal, 1)
	// Ends by itself on SIGINT, and would ignore SIGTERM for 30 s.
	onInt := supervisor.Program{Name: "on-int", Path: "/bin/sh", Args: []string{"-c", "trap 'exit 0' INT; trap '' TERM; sleep 30 & wait"}, StopSignal: syscall.SIGINT}
	r := newRunner(supervisor.Stop, c, signals, onInt)
	go func() {
		time.Sleep(200 * time.Millisecond)
		signals <- syscall.SIGTERM
	}()
	start := time.Now()
	if code := runFor(t, r, 10*time.Second); code != 0 {
		t.Fatalf("exit status %d, want 0", code)
	}
	if took := time.Since(start); took > 3*time.Second {
		t.Fatalf("stopping took %s: the program did not get SIGINT, its own stop signal", took)
	}
}

func TestExitStatus(t *testing.T) {
	if got := exitStatus(nil); got != 0 {
		t.Fatalf("exitStatus(nil) = %d", got)
	}
	if got := exitStatus(errors.New("not an exit")); got != 1 {
		t.Fatalf("exitStatus(other error) = %d, want 1", got)
	}
	if got := exitStatus(exec.Command("/bin/sh", "-c", "exit 42").Run()); got != 42 {
		t.Fatalf("exitStatus(exit 42) = %d", got)
	}
	if got := exitStatus(exec.Command("/bin/sh", "-c", "kill -15 $$").Run()); got != 128+15 {
		t.Fatalf("exitStatus(killed by 15) = %d, want 143", got)
	}
}
