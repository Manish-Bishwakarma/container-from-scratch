// containers-from-scratch: a tiny container runtime in Go.
//
//	containers-from-scratch run <cmd> [args...]   (like: docker run <image> <cmd> <args>)
//
// HOW IT WORKS: the run/child re-exec pattern
//
// A container is just a normal Linux process started inside new namespaces.
// The catch is WHEN we can configure it:
//
//   - Before we start the command we are not in the new namespace yet, so
//     calling Sethostname here would rename the HOST.
//   - After cmd.Run() returns the command has already finished.
//
// So the program starts itself a second time:
//
//	run    what you type. Starts /proc/self/exe (this same binary) as "child",
//	       asking the kernel for new namespaces via Cloneflags.
//	child  now INSIDE the new namespaces. Sets the container up (cgroup
//	       limit, hostname, root dir, /proc), then starts <cmd> <args>.
//
//	you --> run --(clone + new namespaces)--> child --(fork/exec)--> <cmd>
//
// "child" is internal. Never run it by hand: outside a namespace it would
// rename your real host.
//
// Isolates a process with UTS, PID and mount namespaces, chroot, a private
// /proc and a cgroup v2 limit of 20 tasks. Error messages name the failed step.
package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"syscall"
)

// rootfs is the directory the container will use as its "/".
// Create it once with: sudo ./setup-rootfs.sh
const rootfs = "/container-fs"

const containerHostname = "container"

// cgroupDir is the container's cgroup (v2 only). child() creates it and
// joins it; run() removes it after the container exits.
const (
	cgroupRoot = "/sys/fs/cgroup"
	cgroupDir  = cgroupRoot + "/demo-container"
)

const usage = `Usage:
  containers-from-scratch run <cmd> [args...]

Example:
  sudo ./containers-from-scratch run /bin/bash
`

func main() {
	if len(os.Args) < 2 {
		fatalUsage()
	}
	switch os.Args[1] {
	case "run":
		if len(os.Args) < 3 {
			fatalUsage()
		}
		run()
	case "child": // internal: started by "run", not meant to be typed
		if len(os.Args) < 3 {
			fatalUsage()
		}
		child()
	case "-h", "--help", "help":
		fmt.Print(usage)
	default:
		fatalUsage()
	}
}

// run re-executes this binary as "child" inside new UTS, PID and mount namespaces.
func run() {
	fmt.Printf("Running %v\n", os.Args[2:])

	// A previous run that was killed (Ctrl+C, kill -9) may have left its
	// cgroup behind. Removing it fails harmlessly if it is still in use.
	_ = os.Remove(cgroupDir)

	cmd := exec.Command("/proc/self/exe", append([]string{"child"}, os.Args[2:]...)...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr

	// CLONE_NEWUTS: new hostname namespace.
	// CLONE_NEWPID: new PID namespace; the child becomes PID 1 inside it.
	// CLONE_NEWNS:  new mount namespace, so our mounts are not the host's.
	// All need root (CAP_SYS_ADMIN).
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Cloneflags: syscall.CLONE_NEWUTS | syscall.CLONE_NEWPID | syscall.CLONE_NEWNS,
	}

	err := cmd.Run()

	// The cgroup lives on the host and can only be removed once it is empty.
	// The child is a member of it, and after chroot cannot even see it, so
	// only this process, outside the container, can clean it up.
	if rerr := os.Remove(cgroupDir); rerr != nil && !os.IsNotExist(rerr) {
		fmt.Fprintln(os.Stderr, "warning: remove cgroup:", rerr)
	}
	os.Exit(exitCode(err))
}

// child runs inside the new namespaces: configure the container, then
// start the user's command.
func child() {
	fmt.Printf("Running %v\n", os.Args[2:])

	// First, and before chroot: after chroot /sys/fs/cgroup is not visible.
	// Doing it first also fails fast, before anything else is changed.
	cg()

	// Must happen BEFORE the command starts: bash reads the hostname once at
	// startup. Safe here: we are in our own UTS namespace, so the host's
	// hostname is untouched.
	must("set hostname", syscall.Sethostname([]byte(containerHostname)))

	// Make every mount private BEFORE chroot and before we mount anything.
	// systemd hosts mark "/" as shared, so otherwise the /proc mount below
	// would propagate back into the host. After chroot "/" is no longer a
	// mount point, and this call would fail with EINVAL.
	must("make / private", syscall.Mount("none", "/", "", syscall.MS_REC|syscall.MS_PRIVATE, ""))

	// The container's root directory is now our rootfs. chroot does not move
	// the working directory, so chdir("/") is required, or we could still be
	// standing in a directory outside the new root.
	must("chroot "+rootfs+" (run setup-rootfs.sh?)", syscall.Chroot(rootfs))
	must("chdir /", syscall.Chdir("/"))

	// A fresh procfs, mounted from inside our PID namespace: ps now lists
	// only the container's processes.
	must("mount /proc (does "+rootfs+"/proc exist?)", syscall.Mount("proc", "/proc", "proc", 0, ""))

	cmd := exec.Command(os.Args[2], os.Args[3:]...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	// bash only sets $HOSTNAME when it is not already inherited, and sudo
	// passes the host's value along, so set it explicitly.
	cmd.Env = append(os.Environ(), "HOSTNAME="+containerHostname, "LC_ALL=C")

	// Keep the command's result instead of exiting: os.Exit skips defers and
	// would skip the cleanup below. We exit only after unmounting.
	err := cmd.Run()

	// Tidy-up. The mount namespace dies with us anyway; a failure here must
	// not hide the command's own exit status, so only warn.
	if uerr := syscall.Unmount("/proc", 0); uerr != nil {
		fmt.Fprintln(os.Stderr, "warning: unmount /proc:", uerr)
	}
	os.Exit(exitCode(err))
}

// cg puts this process, and everything it starts later, into a cgroup that
// allows at most 20 tasks. Processes AND threads count, and the Go runtime
// already uses several threads, so the shell inside gets less than 20.
func cg() {
	// cgroup v2 has cgroup.controllers in its root. On a v1 host the mkdir
	// below would "work" on a plain tmpfs and silently limit nothing.
	_, err := os.Stat(filepath.Join(cgroupRoot, "cgroup.controllers"))
	must("cgroup v2 not found at "+cgroupRoot, err)

	if err := os.Mkdir(cgroupDir, 0755); err != nil && !os.IsExist(err) {
		must("create cgroup", err)
	}
	// Set the limit first, then join, so there is never a moment without it.
	// "permission denied" here as root means the pids controller is not
	// enabled in the parent's cgroup.subtree_control.
	must("set pids.max (is pids enabled in "+cgroupRoot+"/cgroup.subtree_control?)",
		os.WriteFile(filepath.Join(cgroupDir, "pids.max"), []byte("20"), 0700))
	// os.Getpid() is 1 here (our PID inside the new PID namespace). The
	// kernel reads PIDs written to cgroup.procs in the writer's namespace,
	// so "1" means "me". All our threads move together.
	must("join cgroup", os.WriteFile(filepath.Join(cgroupDir, "cgroup.procs"), []byte(strconv.Itoa(os.Getpid())), 0700))
}

func fatalUsage() {
	fmt.Fprint(os.Stderr, usage)
	os.Exit(2)
}

// must stops with a message naming the failed step (no stack trace).
func must(what string, err error) {
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %s: %v\n", what, err)
		os.Exit(1)
	}
}

// exitCode turns the command's result into our own exit status, so that
// `exit 3` inside the container gives 3 outside, with no Go stack trace.
func exitCode(err error) int {
	var ee *exec.ExitError
	switch {
	case err == nil:
		return 0
	case errors.As(err, &ee):
		// Killed by a signal: ExitCode() is -1. Shells report 128+signal.
		if ws, ok := ee.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
			return 128 + int(ws.Signal())
		}
		return ee.ExitCode()
	default:
		fmt.Fprintln(os.Stderr, "error:", err)
		return 1
	}
}