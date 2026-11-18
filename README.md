# memory-policy

How this machine (14 GB RAM) shares memory between the desktop and batch work (local CI, Gradle, pytest,
Ghidra headless, anything an agent launches), so batch work slows down or pauses instead of being killed and the
desktop stays usable. Set up on 2026-11-17 after earlyoom killed 610 processes in 30 days (264 java, 205
claude-desktop) while 9 GB of swap were free.

## Layers, from the kernel up

1. **Swap tier**: zswap (compressed RAM cache) in front of `/swap.img`, no zram. Cold pages go to the file, hot
   swapped pages stay compressed in RAM. `/swap.img` is also the hibernation image: never recreate or resize it
   without updating `resume_offset` on the kernel cmdline.
2. **Protection** (`MemoryLow`): `session.slice` (GNOME Shell) and the desktop app scopes (Chrome, T3 window,
   Claude desktop) are protected from reclaim; the kernel takes memory from everything else first. Agent work runs
   unprotected: T3 puts each agent in `app.slice/app-t3code.slice/app-t3code-agents.slice/...`. With
   `memory_recursiveprot`, `app.slice`'s MemoryLow is set to the sum of its protected scopes, so no protection
   leaks to the agents. The ancestors (`user.slice`, `user-1000.slice`, `user@1000.service`) carry the total, or
   the protection below them has no effect.
3. **Admission and history** (`heavy`, in `~/.local/bin`): a batch job starts when its estimated peak fits; one
   that can never fit fails at once (exit 125). Peaks are recorded per command and input size in
   `~/.local/state/heavy/history.tsv`.
4. **Governor** (`heavy-governor.service`): pauses cgroups in `heavy.slice` with the cgroup freezer when free
   memory runs low and sends their memory to swap with `memory.reclaim`; resumes them when memory is back.
5. **earlyoom**: last resort; acts only when RAM < 5 % and swap < 10 % free, victim by `oom_score` (agent
   children carry `oom_score_adj` 800).

## Install

```bash
cd ~/dev/dotfiles
stow --no-folding -t ~ memory-policy          # units + ~/.local/bin/heavy
systemctl --user daemon-reload
systemctl --user enable --now heavy-governor.service
sudo memory-policy/install-system.sh          # /etc part, with backups in /var/backups/memory-policy-*
# reboot: zram off and zswap on take effect at boot
```

Tests: `memory-policy/tests/test-heavy.sh` (dummy workloads only, never Gradle).

## Not stowed

`system/` mirrors `/etc` and is installed by `install-system.sh`. `tests/` stays in the repo.
