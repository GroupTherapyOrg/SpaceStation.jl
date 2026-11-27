###
# The agent surface: make the `pluto-collab` CLI PRESENT and DISCOVERABLE so any terminal-based
# coding agent in a SpaceStation session "just works" — no MCP, no plugins, no skills.
#
#  1. ACCESS. `pluto-collab` is a tiny bundled shell script. `Pkg.Apps.add` installs only the
#     `spacestation` Julia entrypoint, so on startup we drop the script next to `spacestation` on PATH
#     (the apps bin dir, which the user already has on PATH to run `spacestation` at all).
#  2. CONNECTION. The integrated terminal exports SPACESTATION_PORT / SPACESTATION_SECRET /
#     SPACESTATION_WORKSPACE, so a tool targets THIS live server with zero discovery (and no
#     ambiguity when several servers run).
#  3. UNDERSTANDING (on by default; opt out with SPACESTATION_AGENTS_MD=0 or --no-agents-md). Drop a
#     managed collab section into the workspace's AGENTS.md and CLAUDE.md — the file conventions
#     coding agents already read. Idempotent (only its own marked block is touched).
###

# The pluto-collab script, embedded at precompile so it ships even when installed purely as an app.
const _PLUTO_COLLAB_PATH = normpath(joinpath(@__DIR__, "..", "bin", "pluto-collab"))
isfile(_PLUTO_COLLAB_PATH) && include_dependency(_PLUTO_COLLAB_PATH)
const PLUTO_COLLAB_SCRIPT = isfile(_PLUTO_COLLAB_PATH) ? read(_PLUTO_COLLAB_PATH, String) : ""

"The directory where `Pkg.Apps` installs app launchers — the same dir that holds the `spacestation` executable, and which the user already has on PATH."
apps_bin_dir() = joinpath(first(DEPOT_PATH), "bin")

"""
    neutralize_app_load_path_pin!()

The `Pkg.Apps` launcher shim for `spacestation` exports

    JULIA_LOAD_PATH=<depot>/environments/apps/SpaceStation

so that `julia -m SpaceStation` boots the server with its *own* dependencies. That is correct for
booting us — but the variable is then inherited by every process the server spawns: notebook
workers (via Malt) and the integrated terminal (which copies our `ENV`). A `JULIA_LOAD_PATH` set to
a single explicit environment drops Julia's default `@` (active project) and `@stdlib` entries, so
inside those children `--project=` / `Pkg.activate` is silently ignored by `using`, and
`Pkg.instantiate` resolves against SpaceStation's internals instead of the user's own project.
(PlutoRunner is loaded into workers through its own boot environment — see `runner/Loader.jl` — so
dropping this pin does **not** affect worker startup; it only stops non-nbpkg notebooks and the
terminal from inheriting our private env.)

Our own `LOAD_PATH` is already materialized in memory, so clearing the *environment variable* here —
once, at startup, before anything is spawned — is a no-op for the running server and lets children
inherit Julia's normal default load path.

Only the app shim's pin is neutralized:
- a `JULIA_LOAD_PATH` the user set themselves keeps the default tokens (`@`, ``, `@stdlib`, …) and
  is left untouched;
- the SSH-remote server is launched with `julia --project=…` (a CLI flag, not an exported env var),
  so it has no pin to clear and this is a no-op there too.
"""
function neutralize_app_load_path_pin!()
    lp = get(ENV, "JULIA_LOAD_PATH", nothing)
    lp === nothing && return
    entries = split(lp, Sys.iswindows() ? ';' : ':')
    # Any default/special token (`@`, empty = "expand default", `@stdlib`, `@v#.#`, `@named`) means
    # the active project is still on the load path — not the bug, and likely user-controlled.
    any(e -> isempty(e) || startswith(e, "@"), entries) && return
    # The Pkg.Apps shim is the only thing that pins a lone app environment (…/environments/apps/…).
    occursin(joinpath("environments", "apps"), lp) || return
    delete!(ENV, "JULIA_LOAD_PATH")
    return
end

"""
    ensure_pluto_collab_installed() -> String | Nothing

Drop the bundled `pluto-collab` CLI next to the `spacestation` app so it's on PATH everywhere
`spacestation` is (external terminals and the integrated terminal alike). Idempotent and
best-effort: only writes when missing or changed, and never throws.
"""
function ensure_pluto_collab_installed()
    isempty(PLUTO_COLLAB_SCRIPT) && return nothing
    # A server that is being tried out beside the one in use (a development copy) must not replace
    # the command the other one installed: both would then run this one's script.
    get(ENV, "SPACESTATION_KEEP_APP_BIN", "") == "1" && return nothing
    try
        bindir = apps_bin_dir()
        isdir(bindir) || mkpath(bindir)
        if Sys.iswindows()
            # The script is bash and curl. On Windows the same command is a `.cmd` that runs the
            # built-in form (collab_cli.jl) with this very Julia and environment, so the name every
            # banner, AGENTS.md and agent uses works in PowerShell and cmd. The bash file is NOT put
            # beside it: a file without an extension on PATH is what PowerShell finds first, and it
            # answers with "How do you want to open this file?".
            rm(joinpath(bindir, "pluto-collab"); force=true)
            dest = joinpath(bindir, "pluto-collab.cmd")
            julia = joinpath(Sys.BINDIR, "julia.exe")
            project = something(Base.active_project(), "")
            shim = "@echo off\r\n\"$(julia)\" --startup-file=no --history-file=no --project=\"$(dirname(project))\" -e \"import SpaceStation; exit(SpaceStation.collab_cli_main(String.(ARGS), pwd()))\" -- %*\r\n"
            (isfile(dest) && read(dest, String) == shim) || write(dest, shim)
            return dest
        end
        dest = joinpath(bindir, "pluto-collab")
        if !isfile(dest) || read(dest, String) != PLUTO_COLLAB_SCRIPT
            write(dest, PLUTO_COLLAB_SCRIPT)
            chmod(dest, 0o755)
        end
        return dest
    catch
        return nothing
    end
end

# --- the opt-in AGENTS.md / CLAUDE.md collab section ---

const _AGENTS_BEGIN = "<!-- SPACESTATION:BEGIN (managed — this block is regenerated by SpaceStation; edit outside it) -->"
const _AGENTS_END = "<!-- SPACESTATION:END -->"
const _LEGACY_AGENTS_BEGIN = "<!-- PLUTOSPACE:BEGIN (managed — this block is regenerated by SpaceStation; edit outside it) -->"
const _LEGACY_AGENTS_END = "<!-- PLUTOSPACE:END -->"

const _AGENTS_BODY = """
## Working on Pluto notebooks

**Almost everything you do in a notebook is plain Julia coding you already know how to do** —
writing functions, wrangling data, fixing bugs, making plots, refactoring. A Pluto notebook is just
a **plain Julia file** (`*.jl` starting with `### A Pluto.jl notebook ###`); **edit it with your
normal file tools** (Read/Edit/Write the `.jl` directly). There is no special API for changing a
notebook, and `pluto-collab` (below) is only for *running* your edits, not for making them. Do not
overthink it: it's ordinary Julia in ordinary cells.

The only Pluto-specific parts are a few lightweight conventions wrapped around that Julia code —
learn them so your edits land in the right cell and stay valid:

- **Cells** are delimited by `# ╔═╡ <uuid>` markers. A cell's code runs from its marker to the next
  one. The `<uuid>` is that cell's stable id (a v4 UUID) — used everywhere else in the file.
- **Cell order and fold state** live in the `# ╔═╡ Cell order:` block at the END of the file. It
  lists every cell's UUID in the order it appears in the notebook, each line prefixed by a pipe that
  sets whether that cell's **code (its input) is shown or folded**:
  - `# ╠═<uuid>` → code **shown**
  - `# ╟─<uuid>` → code **hidden / folded** (input collapsed; the normal state for Markdown / prose
    cells, which then display only their rendered output)
- The **Cell order block is authoritative** for display order — not where the `# ╔═╡ <uuid>`
  definition physically sits above.

### How to make common changes (edit the `.jl`)

- **Show or hide a cell's code:** flip that cell's prefix in the Cell order block between `╠═` (show)
  and `╟─` (fold). Do not touch the cell's code — this only changes visibility.
- **Move / reorder a cell:** move its `# ╠═<uuid>` (or `# ╟─<uuid>`) line up or down within the Cell
  order block to the new position. That is what reorders it. (Keeping the `# ╔═╡ <uuid>` definitions
  in the same order is tidy but the Cell order block is what actually decides.)
- **Add a cell:** add a `# ╔═╡ <new-uuid>` block with the code, AND a matching `# ╠═<new-uuid>`
  (or `# ╟─<new-uuid>`) line at the right spot in the Cell order block. Any fresh unique UUID works.
- **Delete a cell:** remove BOTH its `# ╔═╡ <uuid>` code block AND its line in the Cell order block.
- **Cell metadata** (optional) sits on `# ╠═╡ key = value` lines directly after the `# ╔═╡ <uuid>`
  marker — e.g. `disabled = true`, `skip_as_script = true`, `always_stale = true`. A `disabled` cell
  additionally has its code wrapped in `#=╠═╡ … ╠═╡ =#`.

Pluto is **reactive**: what runs, and in what order, follows variable dependencies (topological), not
file order — and each variable/function is defined in exactly **one** cell (duplicate definitions
error; wrap multiple statements in a `begin … end` or `let … end` block). So reordering or folding
cells never changes what executes, only how the notebook reads.

**Bottom line:** write Julia the way you always do. The only extra habits are — keep each definition
in one cell, put multi-statement cells in `begin`/`let` blocks, and when you add, remove, or move a
cell, update the `# ╔═╡ Cell order:` block to match.

### Running your edits (live collaborative session)

Notebooks here may be OPEN in a live lazy-mode SpaceStation server shared with a human. Editing the
`.jl` marks the changed cells **stale** — nothing runs until asked. Their dependents run through
normal Pluto reactivity when those changed cells are explicitly run,
and the human sees the staleness in their browser within ~1s. To apply your changes:

- `pluto-collab status <nb.jl>` — per-cell state (stale / cold / errored / output).
- `pluto-collab run <nb.jl> --stale` — run exactly what's outdated (blocks; exit 1 on error).
  **Never re-run the whole notebook.**
- `pluto-collab restart <nb.jl>` — restart the kernel and re-run everything. Use ONLY to recover a
  **dead/exited worker** ("Process exited" / `TerminatedWorkerException`); interrupt/run can't revive one.
- Every cell's output is also mirrored in `<nb.jl>.pluto-cache.toml` (plain TOML; a deletable cache
  you can read without running anything).

**Live-concurrency guarantees** (server-enforced — parallel agents and a human can work at once):

- Concurrent `run` requests are serialized per notebook; the second recomputes staleness after the
  first finishes, so nothing ever double-executes.
- Editing a cell WHILE it is running is safe: the edit stays pending/stale (outputs are keyed to the
  code that actually ran) — `status` afterwards shows it, `run --stale` applies it.
- A `restart` while another restart is in flight is refused ("already in progress") — poll `status`.
- One caveat: a human's browser edit saves the whole `.jl`; an agent write landing in that same
  instant can be overwritten (the server logs a warning when it happens). Running `status` right
  after your edit confirms the server picked it up.

`pluto-collab` is on your PATH. Inside a SpaceStation terminal the live server is in
`SPACESTATION_PORT` / `SPACESTATION_SECRET`, so `pluto-collab` targets it automatically.

`pluto-collab` needs bash/curl (Unix). On Windows — or anywhere those are missing — use the
identical built-in form `spacestation collab <command> …` (same commands, arguments, and exit
codes; no external dependencies).
"""

_agents_block() = string(_AGENTS_BEGIN, "\n\n", strip(_AGENTS_BODY), "\n\n", _AGENTS_END, "\n")

"Insert or replace the managed SpaceStation block in `content`, preserving everything outside it."
function _upsert_agents_block(content::AbstractString)
    block = _agents_block()
    bi = findfirst(_AGENTS_BEGIN, content)
    ei = findlast(_AGENTS_END, content)
    # Migrate the pre-release PlutoSpace marker in place instead of appending a duplicate block.
    if bi === nothing || ei === nothing
        bi = findfirst(_LEGACY_AGENTS_BEGIN, content)
        ei = findlast(_LEGACY_AGENTS_END, content)
    end
    if bi !== nothing && ei !== nothing && first(bi) <= first(ei)
        pre = rstrip(content[1:prevind(content, first(bi))])
        # Normalize only the separator whitespace around the managed region. Without rstrip here,
        # the unconditional final newline below adds one more blank line on every workspace open.
        post = strip(content[nextind(content, last(ei)):end])
        return join(filter(!isempty, [pre, rstrip(block), post]), "\n\n") * "\n"
    end
    base = rstrip(content)
    return (isempty(base) ? "" : base * "\n\n") * block
end

"""
    ensure_agents_md(dir; files=("AGENTS.md", "CLAUDE.md"))

Ensure the managed collab section exists in `<dir>/AGENTS.md` (and `CLAUDE.md`). Idempotent: only
the marked block is created/updated; the rest of each file is left untouched. Best-effort.
"""
function ensure_agents_md(dir::AbstractString; files=("AGENTS.md", "CLAUDE.md"))
    isdir(dir) || return
    for name in files
        path = joinpath(dir, name)
        try
            old = isfile(path) ? read(path, String) : ""
            new = _upsert_agents_block(old)
            new == old || write(path, new)
        catch
        end
    end
end

"""
    ensure_git_exclude(dir; files)

Keep the seeded files out of `git status` without touching anything shareable: append them to
`.git/info/exclude`, the repo-local, never-committed cousin of `.gitignore`. This is what makes
opt-in seeding polite — the files exist for agents, and git treats them as invisible machine-local
artifacts (issue #73: "Git wants to add and track them as soon as I open a project"). Best-effort:
skipped when `dir` isn't a git repo, when `.git` is a worktree pointer file, or when the entries
are already present (also honors an existing tracked file: exclude only affects untracked paths).
"""
function ensure_git_exclude(dir::AbstractString; files=("AGENTS.md", "CLAUDE.md"))
    gitdir = joinpath(dir, ".git")
    isdir(gitdir) || return  # not a repo, or a worktree pointer file — leave it alone
    path = joinpath(gitdir, "info", "exclude")
    try
        old = isfile(path) ? read(path, String) : ""
        lines = split(old, '\n')
        missing = [name for name in files if !any(l -> strip(l) == name || strip(l) == "/" * name, lines)]
        isempty(missing) && return
        addition = "# SpaceStation agent surface (machine-local; seeded on request)\n" * join(("/" * name for name in missing), "\n") * "\n"
        mkpath(dirname(path))
        write(path, (isempty(old) || endswith(old, "\n") ? old : old * "\n") * addition)
    catch
    end
    return
end

"""
When a folder workspace is open, refresh its AGENTS.md/CLAUDE.md collab section so any coding agent
discovers the pluto-collab workflow.

**Refresh-only by default** (issue #73): a fresh folder is NEVER seeded silently — people who
don't use AI agents shouldn't find generated files in `git status` just for opening a project.
Unset, the managed block is only refreshed where it ALREADY exists (a workspace that opted in
once keeps getting updates). Opt in with `SPACESTATION_AGENTS_MD=1` or `--agents-md` (seeds new
folders too); opt out entirely with `=0` (also `false`/`no`/`off`) or `--no-agents-md`. The
legacy `PLUTOSPACE_AGENTS_MD` name remains accepted. Whenever files are written, they are also
added to `.git/info/exclude` so even opted-in repos keep a clean `git status`. Only runs for a
folder workspace (never for a single-notebook or launcher session — there's no project root to
seed).
"""
function maybe_write_agents_md(session)
    setting = get(ENV, "SPACESTATION_AGENTS_MD", get(ENV, "PLUTOSPACE_AGENTS_MD", ""))
    lowercase(strip(setting)) in ("0", "false", "no", "off") && return
    dir = session.options.server.workspace_folder
    dir === nothing && return
    dir = tamepath(dir)
    force = lowercase(strip(setting)) in ("1", "true", "yes", "on")
    if !force
        # refresh-only: touch nothing unless this workspace already carries the managed block
        has_block = any(("AGENTS.md", "CLAUDE.md")) do name
            path = joinpath(dir, name)
            isfile(path) || return false
            content = try read(path, String) catch; "" end
            occursin(_AGENTS_BEGIN, content) || occursin(_LEGACY_AGENTS_BEGIN, content)
        end
        has_block || return
    end
    ensure_agents_md(dir)
    ensure_git_exclude(dir)
    return
end

import SHA

# --- what an agent is told, without a file in the workspace --------------------------------------
#
# An agent that is started in a SpaceStation terminal should know where it is from its first
# prompt, and the person should not have to set anything up for that: no MCP server to configure, no
# AGENTS.md written into their project. Three things do it, and they are the same for every agent:
#
#  1. ONE command, `station`, in every terminal of a workspace. It is a small shell script (this
#     package's `bin/pluto-collab`, which it also still answers to): starting it costs nothing, where
#     `spacestation collab …` costs a Julia start each time.
#  2. A BRIEF: a dozen lines that say what this place is and name the command. `station claude`,
#     `station codex` and `station gemini` start that agent with the brief in its instructions,
#     through the agent's own way of being given some for one session. Nothing is written anywhere.
#  3. A GUIDE the agent reads when it needs it (`station guide <topic>`), and not before: what a
#     notebook file looks like, how a run goes. The brief only says that the guide is there. An agent
#     that was not started by us (any other one, or `claude` typed by hand) is brought up to date by
#     being told to run `station guide`.
#
# The texts lie beside the script as files, written by the server that starts the terminal, so they
# are always the ones for its version, and reading them needs no server.

const AGENT_BRIEF = """
You are in a terminal of SpaceStation, a notebook IDE for Pluto.jl (reactive Julia notebooks). The person you work with has this folder open in their browser, with this terminal in it, and sees its notebooks live: what you change in a notebook shows there within a second.

- A notebook is a plain `.jl` file that starts with `### A Pluto.jl notebook ###`. Change it with your ordinary file tools. A changed cell is only marked stale; nothing runs until it is asked to.
- `{{station}}` is the command for the rest, and it is on PATH here:
    {{station}} new <notebook.jl>            make an empty notebook, opened in their browser
    {{station}} open <file>                  open a notebook (or any file) as a tab in their browser
    {{station}} status <notebook.jl>         every cell: its id, state (stale, errored, …) and output
    {{station}} run <notebook.jl> --stale    run what changed, and what depends on it. Never the whole notebook.
    {{station}} output <notebook.jl> --cell <id>     one cell's whole output; `figure` writes its image to a file
- Before you first write to a notebook file, run `{{station}} guide notebook`: its layout has rules (cell markers, the cell order at the end, one definition per cell) and a notebook that breaks them does not open. `{{station}} guide` lists what else there is.
"""

const AGENT_GUIDE = Dict{String,String}(
    "index" => """
    SpaceStation: what an agent needs to know. Read a topic when you need it.

      {{station}} guide notebook    the notebook file: cells, their order, how to add, move and remove one
      {{station}} guide pluto       how Pluto differs from a script: reactivity, one definition per cell, packages
      {{station}} guide run         running what you changed, reading outputs and figures, recovering a dead process
      {{station}} guide commands    every command of `{{station}}`

    The short of it: a notebook is a plain `.jl` file, changed with ordinary file tools; a change marks
    cells stale; `{{station}} run <notebook.jl> --stale` runs them; `{{station}} status <notebook.jl>` shows
    what came of it. `{{station}} open <file>` puts a file in front of the person, in their browser.
    """,
    "notebook" => """
    The notebook file

    A Pluto notebook is a plain Julia file. It starts with `### A Pluto.jl notebook ###` and a version
    line, and is made of cells:

        # ╔═╡ 3e1f0c2a-7d4b-4c1e-9a52-0b6d8f1e2a31
        x = 1 + 1

        # ╔═╡ 8a2d5b7c-1f3e-4d6a-b9c8-2e4f6a8b0c1d
        md"The answer is \$x."

        # ╔═╡ Cell order:
        # ╟─8a2d5b7c-1f3e-4d6a-b9c8-2e4f6a8b0c1d
        # ╠═3e1f0c2a-7d4b-4c1e-9a52-0b6d8f1e2a31

    - A cell runs from its `# ╔═╡ <uuid>` marker to the next marker. The uuid is the cell's id (any
      fresh v4 UUID), the same one everywhere in the file and in `{{station}} status`.
    - The `# ╔═╡ Cell order:` block at the END decides the order the cells are SHOWN in, one line per
      cell: `# ╠═<uuid>` with its code shown, `# ╟─<uuid>` with its code folded (the usual state for
      a Markdown cell, of which only the result is then seen). Where a cell's code stands in the file
      does not decide its place; this block does.
    - Every cell is in both places: its code under a marker, and its line in the order block. A cell
      in one and not the other is a broken notebook.

    To add a cell: its `# ╔═╡ <new-uuid>` block, AND its line in the order block where it should show.
    To remove one: both. To move one: move its line in the order block. To show or fold its code:
    change `╠═` to `╟─` or back, and leave the code alone.

    A cell holds ONE expression. Several statements go in `begin … end` (their names are the
    notebook's) or `let … end` (their names stay inside). Metadata, when there is any, is on
    `# ╠═╡ key = value` lines right after the marker (`disabled = true`, `skip_as_script = true`); a
    disabled cell's code is also wrapped in `#=╠═╡ … ╠═╡ =#`. Leave the package blocks at the end of
    the file (`PLUTO_PROJECT_TOML_CONTENTS`, `PLUTO_MANIFEST_TOML_CONTENTS`) as they are: Pluto
    writes them.

    `{{station}} new <notebook.jl>` makes a correct empty one, and `{{station}} open` says so at once when a
    file does not load. After a change, `{{station}} status <notebook.jl>` shows whether the server took it.
    """,
    "pluto" => """
    How a Pluto notebook differs from a script

    - It is REACTIVE. A cell runs when something it reads has changed, and what reads its names runs
      after it. The order of execution follows who uses what, never the order on the page. Moving
      or folding a cell changes how the notebook reads, not what it computes.
    - A name is defined in ONE cell. `x = 1` in two cells is an error in both, and so is a function
      with methods spread over cells (put them in one `begin … end`). To change a value, change the
      cell that defines it; `x += 1` in another cell is a second definition.
    - No hidden state: a cell's result is a function of its code and of the cells it reads. Do not
      rely on having run things in some order by hand.
    - Packages: write `using Plots` (or `import`) in a cell. Pluto installs it and records the
      versions inside the notebook file, so the notebook carries its own environment. Do not
      `Pkg.add` by hand, and do not add `Pkg.activate` unless the notebook already uses a project of
      its own (then it does so in an early cell, and keeps doing so).
    - Text is a cell too: `md\"\"\"…\"\"\"`, usually folded. `\$x` in it shows a value and updates with it.
    - Inputs: `@bind n Slider(1:10)` (from PlutoUI) makes `n` follow a slider in the browser. Only the
      person can move it; from here its value is its default.
    - What a cell shows is the value of its expression. End a cell with `;` or `nothing` to show
      nothing. `println` goes to a log under the cell, not to its output.
    - Long computations belong in their own cell, so that changing something else does not run them again.
    """,
    "run" => """
    Running what you changed

    The notebooks here are open in a live server that the person watches in their browser. Changing
    the `.jl` marks the changed cells STALE; nothing runs by itself.

      {{station}} status <notebook.jl>            every cell: id, state (STALE, COLD, ERRORED, …), a digest of its output
      {{station}} run <notebook.jl> --stale       run what is stale and what depends on it. Waits. Exit 1 when a cell errored.
      {{station}} run <notebook.jl> --cell <id>   run these cells (and what depends on them)
      {{station}} output <notebook.jl> --cell <id>     one cell's whole output, not cut short
      {{station}} figure <notebook.jl> --cell <id> [--out f.png]   its image, as a file you can look at
      {{station}} interrupt <notebook.jl>         stop what is running
      {{station}} restart <notebook.jl>           a new process, and everything run again

    - Never run the whole notebook to apply a change: `--stale` runs exactly what needs it.
    - `restart` is only for a process that has DIED ("Process exited", TerminatedWorkerException).
      It costs every computation in the notebook.
    - A notebook has to be open in the server for these: `{{station}} open <notebook.jl>` opens it (and
      shows it to the person). COLD means its outputs are from an earlier session and it has not run
      in this one: `run --stale` runs what is needed.
    - Outputs are also kept in `<notebook.jl>.pluto-cache.toml`, readable without a server.

    You and the person can work at once. Runs of one notebook wait for each other, so nothing runs
    twice. Changing a cell while it runs is safe: the change stays stale and is applied by the next
    `run --stale`. One thing to know: when the person edits in the browser, the browser saves the
    whole file, and a write of yours in that same instant can be lost; `status` after your change
    shows whether it is there.
    """,
    "commands" => """
    {{station}}: every command

      {{station}} guide [topic]                         this guide
      {{station}} new <notebook.jl>                     an empty notebook, opened in the person's browser
      {{station}} open <file>                           a notebook or any file, as a tab in their browser
      {{station}} status <notebook.jl> [--json]         per cell: id, state, output digest
      {{station}} output <notebook.jl> --cell <id> [--json]
      {{station}} figure <notebook.jl> --cell <id> [--out <file>]
      {{station}} run <notebook.jl> --stale | --cell <id>…
      {{station}} interrupt <notebook.jl>
      {{station}} restart <notebook.jl>
      {{station}} notebooks                             the notebooks that are open
      {{station}} claude | codex | gemini [arguments]   start that agent with this guide's brief in its instructions

    Exit codes: 0 fine, 1 a cell errored, 2 no server, not open, or a wrong argument.
    `new` and `open` work in a terminal of a SpaceStation workspace (they reach the browser tab that
    terminal is in). The others work from any terminal on the machine.
    """,
)

# the same indentation is used for every line of a topic above; it is taken off here
_guide_text(s::AbstractString) = join((startswith(l, "    ") ? l[5:end] : l for l in split(rstrip(s), '\n')), "\n") * "\n"

"What goes beside the `station` script: file name (relative) => its text."
function agent_tool_files()::Vector{Pair{String,String}}
    files = Pair{String,String}["station" => PLUTO_COLLAB_SCRIPT, "pluto-collab" => PLUTO_COLLAB_SCRIPT,
        joinpath("spacestation-agent", "brief.md") => AGENT_BRIEF]
    for topic in sort!(collect(keys(AGENT_GUIDE)))
        push!(files, joinpath("spacestation-agent", "guide", topic * ".md") => _guide_text(AGENT_GUIDE[topic]))
    end
    files
end

const _AGENT_TOOLS_DIR = Ref{Union{Nothing,String}}(nothing)
const _AGENT_TOOLS_LOCK = ReentrantLock()

"""
    ensure_agent_tools() -> String | Nothing

The directory that holds `station` and what it tells an agent, made if it is not there. It goes on
the PATH of every terminal this server starts. It is in the server's own state directory (on a
cluster that is the node's disk), and it is named by what is in it: two servers of two versions on
one machine each have their own, and neither changes the other's under a running agent.
`nothing` where there is no such script (Windows, for now).
"""
function ensure_agent_tools()::Union{Nothing,String}
    (Sys.iswindows() || isempty(PLUTO_COLLAB_SCRIPT)) && return nothing
    lock(_AGENT_TOOLS_LOCK) do
        _AGENT_TOOLS_DIR[] === nothing || return _AGENT_TOOLS_DIR[]
        try
            files = agent_tool_files()
            id = bytes2hex(SHA.sha256(join(("$(n)\0$(t)" for (n, t) in files), "\0")))[1:12]
            dir = joinpath(dirname(dirname(collab_registry_dir())), "spacestation", "tools-" * id)
            if !isfile(joinpath(dir, ".complete"))
                for (name, text) in files
                    path = joinpath(dir, name)
                    mkpath(dirname(path))
                    write(path, text)
                    occursin("spacestation-agent", name) || chmod(path, 0o755)
                end
                write(joinpath(dir, ".complete"), "")
            end
            _AGENT_TOOLS_DIR[] = dir
        catch e
            @warn "could not put the station command in place; terminals will not have it" error = sprint(showerror, e)
            nothing
        end
    end
end

"The agents a terminal can be started with: what the page shows, and what is typed for each."
const TERMINAL_AGENTS = ["claude" => "Claude Code", "codex" => "Codex", "gemini" => "Gemini"]
