# containers-from-scratch

A minimal container runtime in Go. It runs a command inside an isolated environment using only Linux kernel primitives: **namespaces**, **chroot** and **cgroup v2**. No Docker, no runc, nothing outside Go's standard library.

📝 [Project Documentation](https://github.com/Manish-Royan/devops-learning-lab/tree/main/projects/go-infra-projects/building-container-from-scratch-in-go) 

## What this is

This project implements, in about 200 lines of Go, the core of what `docker run` does: start a process, give it its own hostname, process tree, mount table and root filesystem, and cap its resource usage. It demonstrates that a container is an ordinary Linux process with isolation applied by the kernel, not a lightweight virtual machine.

```
docker run <image> <cmd> <args>                   # what Docker does
sudo ./containers-from-scratch run <cmd> <args>   # what this does (rootfs = a directory, no image)
```

## Architecture

```mermaid
flowchart LR
    U["sudo ./containers-from-scratch<br/>run /bin/bash"] --> R["run<br/>host namespaces"]
    R -->|"clone(2): new UTS, PID<br/>and mount namespaces"| C["child<br/>PID 1 of the container"]
    C -->|"configures from the inside"| L
    subgraph L["Isolation layers"]
        direction TB
        L1["UTS namespace<br/>private hostname"]
        L2["PID namespace<br/>own process tree"]
        L3["Mount namespace<br/>private mounts and /proc"]
        L4["chroot<br/>rootfs becomes /"]
        L5["cgroup v2<br/>pids.max = 20"]
    end
    L --> X["/bin/bash<br/>the contained command"]

    style U fill:#bbdefb,color:#000
    style R fill:#f9a825,color:#000
    style C fill:#4ecdc4,color:#fff
    style X fill:#c8e6c9,color:#000
```

## Features

- **UTS isolation:** the container has its own hostname; the host's is never touched
- **PID isolation:** the container has its own process tree, starting at PID 1
- **Mount isolation:** mounts made inside never appear on the host
- **chroot:** the container sees a minimal root filesystem, not the host's
- **Private `/proc`:** `ps` lists only the container's processes
- **cgroup v2 `pids.max`:** a container is capped at 20 tasks, so a fork bomb cannot reach the host
- **Exit status propagation:** `exit 3` inside gives `3` outside
- **Signal-aware exit codes:** a command killed by a signal exits `128 + signal` (137 for SIGKILL)
- **Clean teardown:** the cgroup and mounts are removed on exit, and a stale cgroup from a killed run is cleaned up on the next start
- **Readable failures:** every setup step reports which step failed

## Requirements

- Linux with **cgroup v2 and systemd** (developed and verified on Fedora 45)
- **Go 1.23+**
- **root** (`sudo`): creating namespaces needs `CAP_SYS_ADMIN`
- **`dnf5`** for the rootfs builder (Fedora 41+); on other distributions, provide a root filesystem at `/container-fs`

## Quickstart

```bash
git clone https://github.com/Manish-Bishwakarma/container-from-scratch.git
cd container-from-scratch

sudo ./setup-rootfs.sh                    # one time: minimal Fedora rootfs at /container-fs
go build -o containers-from-scratch .
sudo ./containers-from-scratch run /bin/bash
```

`child` is an internal subcommand that `run` starts for you. It is never run by hand: outside a new namespace it would rename the host.

## What it looks like inside

```console
$ sudo ./containers-from-scratch run /bin/bash
Running [/bin/bash]
Running [/bin/bash]
bash-5.3# hostname
container
bash-5.3# ps aux
USER         PID %CPU %MEM    VSZ   RSS TTY      STAT START   TIME COMMAND
root           1  0.0  0.0 1227692 2676 ?        Sl   04:52   0:00 /proc/self/exe child /bin/bash
root           7  0.0  0.0   4608  4128 ?        S    04:52   0:00 /bin/bash
root           9  0.0  0.0   5840  3756 ?        R+   04:53   0:00 ps aux
bash-5.3# ls /
afs  bin  boot	dev  etc  home	lib  lib64  media  mnt	opt  proc  root  run  sbin  srv  sys  tmp  usr	var
bash-5.3# cat /proc/self/cgroup
0::/demo-container
bash-5.3# cat /home/manishbishwakarma/host-secret.txt
cat: /home/manishbishwakarma/host-secret.txt: No such file or directory
```

Fork bomb in one line: running `:(){ :|:& };:` inside the container makes bash report `fork: retry: Resource temporarily unavailable` once the cgroup's 20-task limit is hit, while the host stays responsive (load average about 0.8).

## How it works

`run` does not configure the container itself: a namespace can only be configured from inside, and the kernel creates one only when a process starts. So `run` re-executes its own binary (`/proc/self/exe`) as `child`, asking `clone(2)` for new UTS, PID and mount namespaces. `child` is therefore PID 1 of the container. It finishes the setup from the inside, then starts the requested command. When the command exits, `child` unmounts `/proc` and exits with the command's status, and `run` removes the cgroup and exits with the same status.

```mermaid
flowchart TD
    A["1. join cgroup, pids.max = 20"] --> B["2. set hostname"]
    B --> C["3. make mounts private"]
    C --> D["4. chroot into the rootfs, chdir /"]
    D --> E["5. mount a fresh /proc"]
    E --> F["6. run the command"]
    F --> G["7. unmount /proc, exit with the command's status"]

    style A fill:#fff9c4,color:#000
    style D fill:#bbdefb,color:#000
    style F fill:#c8e6c9,color:#000
```

## Verification

```bash
sudo ./verify.sh                # checks every isolation layer, exit codes and cleanup
sudo ./verify.sh --with-bomb    # also runs the fork bomb (only after the limit is proven)
bash ./ci/check.sh              # smoke test: no root, no rootfs
```

`verify.sh --with-bomb` runs 39 checks, all passing on Fedora 45. GitHub Actions builds the binary and runs `ci/check.sh` on every push.

## Limitations

- **chroot is not a security boundary.** The contained command runs as real root; this is an isolation demo, not a sandbox.
- **`/dev` is empty** in the rootfs, so redirecting to `/dev/null` inside the container fails.
- **One container at a time** (the cgroup name is fixed).
- **cgroup v2 is required.** On a cgroup v1 host the program refuses to start rather than silently applying no limit.
- **The container shares the host's network.** There is no network namespace.
