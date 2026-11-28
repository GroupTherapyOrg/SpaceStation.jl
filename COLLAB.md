# SpaceStation collaboration: humans and agents on one live notebook

SpaceStation's **lazy reactive mode** (the default): a human in the browser and any number of
external tools (coding agents, scripts, CI) work on the **same live notebook session** —
same kernel, same state, both sides see everything in real time — using nothing but
**files, plain HTTP, and a tiny CLI**. No MCP servers, no plugins, no agent integrations:
any tool that can edit a file and run `curl` already works.

## Start

```julia
import SpaceStation
SpaceStation.run()        # lazy collab mode is the default
```

(or `spacestation` from a terminal, once installed as an app). Lazy mode means three things:

1. **Edits mark cells stale instead of running them.** When the notebook `.jl` file changes
   on disk (lazy mode watches it automatically), the edited cells get the familiar yellow
   *modified* marker in the browser — the exact same look as typing in a cell yourself —
   within about a second, and **nothing executes**. A "N cells are stale (RUN)" notice
   appears; click it (or run any cell) when *you* decide. Exactly like normal Pluto: running
   a cell re-runs its dependents reactively, and *other* cells' pending changes are never
   dragged in — they apply only when their own cells run (one by one, or all at once with
   Ctrl+S). The one exception is workspace-cold cells restored from cache after a restart:
   those are pulled in automatically when needed, because their values don't exist in the
   kernel yet.

2. **Outputs survive restarts.** After every run, outputs and execution keys are written to
   `<notebook>.jl.pluto-cache.toml` — a plain-TOML, deletable cache sidecar. Reopening the
   notebook restores every output whose code (and upstream results) are unchanged, instantly,
   without running anything. Cells edited while the server was off show up stale.
   The sidecar doubles as a *machine-readable view of all outputs*: any tool can read
   results by reading that file. (Add `*.pluto-cache.toml` to `.gitignore`.)

3. **A live HTTP API + CLI.** Every running server writes a connection file to
   `~/.local/state/pluto/servers/<node>-<port>.json` (port + access secret — the Jupyter
   connection-file idiom; the `<node>` prefix keeps servers on a shared `$HOME`, one per
   HPC compute node, from colliding). The `bin/station` CLI uses it to find your server:

   ```
   station status notebook.jl            # per-cell: stale / cold / errored / output (digest)
   station run notebook.jl --stale       # run all stale cells; blocks; exit 1 on error
   station run notebook.jl --cell <id>   # run one cell (+ its stale/cold ancestors)
   station output notebook.jl --cell <id>  # read one cell's full output (status truncates; this doesn't)
   station figure notebook.jl --cell <id>  # save one cell's rendered image to a file (PNG/SVG/…)
   station interrupt notebook.jl         # stop a running notebook
   station restart notebook.jl           # restart kernel + re-run all — recover a dead worker
   station status notebook.jl --json     # same, structured
   ```

   **Cross-platform:** `station` is a bash script (needs `curl`/`sed`, i.e. Unix). The exact
   same commands are also built into the app as `station <cmd> …` — pure Julia, no
   external dependencies — so the agent surface works identically in a Windows PowerShell/cmd
   terminal. Either form uses `SPACESTATION_PORT`/`SPACESTATION_SECRET` when set (inside a SpaceStation
   terminal) and the connection file otherwise.

   **`status` reflects the file, always.** It re-syncs the notebook from disk on every call, so an
   agent that edits `nb.jl` and immediately runs `status` sees the correct stale set right away —
   it never has to wait for the ~½-second file watcher to catch up. (Syncing is read-only in lazy
   mode: it marks cells stale, never runs or rewrites the file.)

   Runs requested over HTTP go through the same execution queue as browser runs — you watch
   the agent's cells turn amber → running → green live in your browser, and vice versa.

## Staleness is verified, not guessed

Each cell records an **execution key**: a hash of its own code plus the *result hashes* of
the cells it depends on (a verifying trace, as in build systems). Stale marks are checked
against these keys, so:

- **Reverting an edit un-stales everything** — no runs needed.
- **Early cutoff**: if a cell re-runs but produces the same result, its dependents are
  un-marked automatically.
- **Restart verification**: cached outputs are only trusted when the keys prove that code
  and upstream results are unchanged.

Impure cells (`rand()`, time, I/O) can opt out with cell metadata `always_stale = true`
(in the file: a `# ╠═╡ always_stale = true` line) — their cached outputs are never trusted.

A restored notebook's cells are **workspace-cold**: the display is current, but the kernel
hasn't computed them in this process. Cold cells are pulled in exactly like stale ones the
first time something downstream runs (including bond/slider updates), so the session heals
itself on demand.

## The agent workflow (any agent, any terminal)

```text
1. (human)  spacestation nb.jl
2. (agent)  edits nb.jl with its normal file tools         ← human sees cells go stale, live
3. (agent)  station status nb.jl                      ← sees exactly what's stale
4. (agent)  station run nb.jl --stale                 ← human watches cells run, live
5. (agent)  reads outputs from the run response, status, or nb.jl.pluto-cache.toml
```

Expensive unrelated cells are never re-run: only the stale closure executes.

### Unattended / overnight loops (recovering a dead worker)

A notebook's worker can die mid-run — out-of-memory, a segfault in native code (CUDA/BLAS),
an explicit `exit()`. The editor then shows **"Process exited — restart"** and Pluto raises
`Malt.TerminatedWorkerException`. At that point `interrupt` is useless (nothing is running) and
`run` has no live process to run into — an unattended agent must **restart**:

```
station restart nb.jl     # fresh kernel, re-runs the whole notebook; blocks; exit 1 on error
```

`restart` re-runs *everything*, so reserve it for an actual crash — on a plain cell error, fix the
cell and `run` again instead. A self-healing "run all night" loop is then:

```bash
while :; do
  station run nb.jl --stale && { sleep 60; continue; }   # clean → wait, go again
  # run failed; if the worker is gone (not just a cell error) bring it back, then keep looping
  station status nb.jl | grep -q 'process: no_process' && station restart nb.jl
  sleep 60
done
```

### What an agent is told

Nothing is written into your project. An agent started with `station claude`, `station codex` or
`station agy` (the terminal's agent button types exactly that) has a brief of a dozen lines in its
instructions: where it is, that a notebook is a plain `.jl` file changed with ordinary file tools,
and the commands of `station`. The rest it reads when it needs it:

```
station guide              the topics
station guide notebook     the notebook file: cells, their order, how to add, move and remove one
station guide pluto        how Pluto differs from a script
station guide run          running what changed, reading outputs, recovering a dead process
station guide commands     every command
```

The texts are the ones of the version that is running (they lie beside the `station` script), so
they do not go stale in a repository. Any agent that was not started this way is brought up to
date by being told to run `station guide`.

How each program is handed the brief for one session:

| | |
|---|---|
| Claude Code | `--append-system-prompt-file <brief>` |
| Codex | `-c developer_instructions=<brief>` |
| Antigravity | `--add-dir <a folder whose AGENTS.md is the brief>` |
| Gemini CLI | as its first message (it has no way to add instructions for a session) |
| one of your own | a line `id \| name \| command with {brief}` in `~/.config/spacestation/agents` |

### AGENTS.md

For agents that are never started in a workspace's terminal (an editor's own agent, say),
`spacestation --agents-md` writes three lines into the workspace's `AGENTS.md` and `CLAUDE.md`
that name `station guide`. They are never written unasked; where they are, they are kept current
(a long block from an earlier version becomes the three lines), `--no-agents-md` stops that, and
the files are kept out of `git status` through `.git/info/exclude`.

### Sandboxes and permissions

`station` talks to the workspace's server on this machine (127.0.0.1). An agent whose commands
run in a sandbox without network cannot reach it; `station` then says so, and that the way on is
to ask the person, not to work around it.

- **Codex** is such an agent. Started through `station codex`, its sandbox is given 127.0.0.1 and
  nothing else for that session (a permission profile that extends the one you have, with the
  network limited to that address by Codex's own proxy). It is not added when you say how the
  session is sandboxed yourself (`-s`, `-P`, a `-c` of those settings), when your sandbox is a
  profile of your own, or with `STATION_CODEX_SANDBOX=keep`.
- **Claude Code** is allowed the `station` commands that only read and show for the session
  (`--allowedTools`); `station run`, `restart`, `interrupt`, `new` and `figure` it asks for.
- What a notebook runs is run by the notebook's process, outside any agent's sandbox.

## Compatibility

- `--autorun` / `on_code_change="autorun"` is byte-for-byte vanilla Pluto behavior.
- Notebook files stay fully compatible with upstream Pluto in both directions.
- The sidecar and connection files are pure caches/metadata — safe to delete at any time.

## End-to-end test

```
bash test/collab_acceptance.sh
```
