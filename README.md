# heavy

Queues memory-heavy commands on Linux and runs them by priority as memory frees up. Under memory pressure, running jobs are frozen, swapped out and resumed automatically.

`heavy` runs a command (a build, a test suite, any batch job) in its own cgroup on Linux. When memory gets tight,
it freezes the newest job and moves its memory to swap. When memory is free again, the job continues from the
point where it stopped. Other programs stay responsive, and no job is killed for memory.

```console
$ heavy ./gradlew test
heavy: paused, low free memory (resumes by itself)
heavy: resumed
BUILD SUCCESSFUL in 4m 12s
```

## Table of Contents

- [Background](#background)
- [Install](#install)
- [Usage](#usage)
- [Configuration](#configuration)
- [How it works](#how-it-works)
- [Limitations](#limitations)
- [Contributing](#contributing)
- [License](#license)

## Background

Several heavy jobs that run at the same time add up their memory peaks. Some examples: coding agents that each
start a test suite, a monorepo build next to an IDE, or CI runners that share a host. When RAM runs out, the kernel
or an OOM daemon kills a process. Often that is the job you were waiting for. Sometimes it is your browser or
editor.

`heavy` handles memory pressure in three steps:

1. **Admit** a job only when its expected peak fits in free memory.
2. **Pause** a running job when memory is low. Do not kill it.
3. **Resume** the paused job when memory comes back.

It uses only standard parts of Linux: the cgroup v2 freezer, `memory.reclaim` and systemd units. It is one bash
script and one systemd user service.

On a 14 GB workstation that runs several coding agents and their test suites in parallel, these were the results
in the first 48 hours:

| | Before | With `heavy` |
|---|---|---|
| Processes killed by earlyoom | ~20 per day | 0 |
| Kernel OOM kills | 4 in 30 days | 0 |
| Jobs run through `heavy` | | 213, none killed |
| Pauses | | 5, 18 to 27 s each |

## Install

### Requirements

`heavy` runs on any Linux distribution that has:

- **Linux kernel 5.19 or newer**, for `memory.reclaim` and `memory.peak`. Check with `uname -r`.
- **systemd** as the init system, with a user session (`systemctl --user` works).
- **cgroup v2** (the unified hierarchy). Check with `stat -fc %T /sys/fs/cgroup`, which must print `cgroup2fs`.
- **Swap**, a file or a partition. Without swap, a paused job keeps its memory. Check with `swapon --show`.
- `bash`, `awk` and GNU `stow`.

Most current distributions with systemd meet these requirements: Debian 12, Ubuntu 24.04, Fedora, Arch Linux and
openSUSE Tumbleweed. Ubuntu 22.04 meets them with the HWE kernel. Distributions without systemd (Alpine, Void,
Gentoo with OpenRC) are not supported. macOS and Windows have no cgroups and are not supported.

### Steps

```sh
git clone https://github.com/MateDominguez/heavy
stow --no-folding -t ~ heavy                  # links ~/.local/bin/heavy and the systemd user units
systemctl --user daemon-reload
systemctl --user enable --now heavy-governor.service
```

Make sure `~/.local/bin` is in your `PATH`. To check the install, run `heavy true`. It must exit with code 0.

### Updating

```sh
git -C heavy pull
systemctl --user restart heavy-governor.service
```

### Uninstalling

```sh
systemctl --user disable --now heavy-governor.service
stow -D -t ~ heavy
```

## Usage

Put `heavy` in front of any command that uses a lot of memory:

```sh
heavy npm test
heavy cargo build --release
heavy pytest -n 4
```

### CLI

```
heavy <command> [args...]         run the command under heavy
heavy --estimate <command>        print the estimated peak in bytes (empty if unknown)
```

Options are environment variables:

| Variable | Effect |
|---|---|
| `HEAVY_INPUT=<path>` | Use the size of this file to estimate the peak, for jobs whose memory grows with their input |
| `HEAVY_KEY=<name>` | Name the job in the history. Default: the command plus its first non-option argument |
| `HEAVY_MEM_GB=<n>` | Use this estimate for this run |
| `HEAVY_PRIORITY=high` | Start before jobs that are already waiting |
| `HEAVY_EXCLUSIVE=1` | Wait until no other job runs, then run alone (for benchmarks) |
| `HEAVY_FORCE=1` | Run even if the job never fits |

Exit codes:

| Code | Meaning |
|---|---|
| the command's code | The job ran, and `heavy` passes its code through |
| 125 | The job's estimated peak is larger than RAM + swap on this host |
| 137, 143 | The job was killed. `heavy` prints whether memory was the cause |

A script that runs under `heavy` can call `heavy` again. The nested call runs directly and cannot deadlock.

### With coding agents

Add one line to the agents' instructions file (`AGENTS.md`, `CLAUDE.md` or similar):

```markdown
Run builds, test suites and other memory-heavy commands as `heavy <command>`.
```

## Configuration

Set these variables in your shell for admission, and in `heavy-governor.service` (`systemctl --user edit
heavy-governor.service`) for the governor. The defaults suit a host with about 16 GB of RAM. Scale them to yours.

| Variable | Default | Meaning |
|---|---|---|
| `HEAVY_MAX_SLOTS` | `2` | Jobs that run at the same time |
| `HEAVY_RESERVE_GB` | `2.5` | Free memory kept aside when a job starts next to others |
| `HEAVY_MEM_GB` | `3` | Estimate for a command that has no history |
| `HEAVY_FREEZE_BELOW_GB` | `2.5` | Pause a job when 2 or more run and available memory is below this |
| `HEAVY_EMERGENCY_GB` | `1.6` | Pause even a single job below this |
| `HEAVY_THAW_ABOVE_GB` | `4` | Resume a paused job above this |
| `HEAVY_SETTLE_S` | `20` | Minimum seconds between two governor actions |
| `HEAVY_WARMUP_S` | `120` | Seconds a new job has to reach its peak before admission stops reserving memory for it |
| `HEAVY_MAX_PSI` | `10` | Do not start jobs while memory pressure (PSI `some avg10`) is above this |

### Protecting other programs (optional)

To keep a program fast while jobs run, give its systemd unit a `MemoryLow` value. The kernel then takes memory from
unprotected processes first. Run `systemd-cgls --user` to find the unit name, then add a drop-in:

```ini
# ~/.config/systemd/user/app-firefox-.scope.d/memory-low.conf
[Scope]
MemoryLow=1G
```

[`.config/systemd/user/`](.config/systemd/user) has examples for a desktop session and three desktop apps.

The protection has effect only if each parent slice also has a `MemoryLow` at least as large. The
[`system/`](system) directory has drop-ins for `user.slice`, `user-1000.slice` and `user@1000.service`. Rename the
last two for your UID (`id -u`).

### System tuning (optional, needs root)

`sudo ./install-system.sh` copies [`system/etc`](system/etc) to `/etc` and saves a backup of each file it replaces
in `/var/backups/memory-policy-*`. It makes these changes:

- the `MemoryLow` drop-ins for the parent slices
- zswap on and zram off, from the next boot
- swap sysctls (`vm.swappiness`, `vm.page-cluster`, watermark factors)
- earlyoom as a last resort: it acts only when available RAM is under 5 % **and** free swap is under 10 %

Read the files before you run it. To undo it, restore the backups.

## How it works

```
heavy <cmd> ──► admission ──► heavy.slice/heavy-<id>.scope ──► command runs
                   │                     ▲
                   │ waits for a slot    │ freeze + memory.reclaim when memory is low
                   │ and free memory     │ thaw when memory is back
                   ▼                     │
             history.tsv            heavy-governor.service
             (peak per command)
```

- **Admission.** A job starts at once when no other job runs. Next to other jobs, it waits for a free slot and
  for enough free memory, minus a reserve, to cover its estimated peak.
- **Governor.** Every few seconds, the governor compares `MemAvailable` with its thresholds. Under pressure, it
  freezes the newest running job and writes to its `memory.reclaim` to move its pages to swap. When memory is
  back, it resumes the oldest paused job. It also manages anything started with
  `systemd-run --user --slice=heavy.slice`.
- **History.** After each run, `heavy` records the job's peak (`memory.peak` plus swap) in
  `~/.local/state/heavy/history.tsv`. The next run of the same job uses it as the estimate.

The header of [`.local/bin/heavy`](.local/bin/heavy) documents every rule.

## Limitations

- **Timeouts keep running.** Wall-clock timeouts inside a paused job (test timeouts, HTTP clients) keep counting.
- **Compressed swap stays in RAM.** With zswap or zram, swapped pages first go to a compressed pool in RAM.
  Memory that compresses badly frees little RAM until the pool writes to disk.
- **The JVM heap does not shrink under `memory.high`.** Only `memory.max` shrinks it. For this reason
  `heavy.slice` has no memory limit, and the governor pauses jobs instead.
- **Opt-in.** Only commands started with `heavy` (or in `heavy.slice`) are managed.

## Contributing

Issues and PRs are welcome. The tests run with `tests/test-heavy.sh "$PWD/.local/bin/heavy"`.

## License

[MIT](LICENSE) © Mateo Dominguez
