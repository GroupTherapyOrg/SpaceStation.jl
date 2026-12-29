###
# The agent surface: an agent in a terminal of a SpaceStation workspace knows where it is and can
# work with the notebooks the person sees, with nothing set up. No MCP server, no plugin, and no
# file written into the person's project.
#
#  1. ONE COMMAND. `station` (bin/station, a shell script; station.cmd on Windows) is on the PATH of
#     every terminal a workspace starts, and it is put beside `spacestation` too, for any other
#     terminal on the machine. Starting it costs nothing.
#  2. THE CONNECTION. A workspace's terminal has SPACESTATION_PORT / SPACESTATION_SECRET (the
#     workspace's server) and SPACESTATION_HUB_PORT / SPACESTATION_HUB_SECRET / SPACESTATION_TERMINAL
#     (the server that owns the terminal and the page around it, and which terminal this is) in its
#     environment, so `station` reaches the right server, and the right browser tab, without looking.
#  3. WHAT IT IS TOLD. A brief of a dozen lines, given to an agent in its own instructions when it
#     is started through `station claude | codex | agy`, and a guide it reads when it needs it
#     (`station guide <topic>`). See "what an agent is told" below.
#
# What there was before: a second command, `pluto-collab` (taken away from where an earlier version
# put it), and a long block written into the workspace's AGENTS.md and CLAUDE.md. The block is now
# three lines that name `station guide`, and it is only ever written where it already is or where
# it was asked for.
###

import SHA

# The script, embedded when the package is compiled, so that it is there however the package was installed.
const _STATION_SCRIPT_PATH = normpath(joinpath(@__DIR__, "..", "bin", "station"))
isfile(_STATION_SCRIPT_PATH) && include_dependency(_STATION_SCRIPT_PATH)
const STATION_SCRIPT = isfile(_STATION_SCRIPT_PATH) ? read(_STATION_SCRIPT_PATH, String) : ""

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

"Write `text` to `path` unless that is what is there. Executable when asked."
function _put_file(path::AbstractString, text::AbstractString; executable::Bool=false)
    if !(isfile(path) && read(path, String) == text)
        mkpath(dirname(path))
        write(path, text)
    end
    executable && chmod(path, 0o755)
    nothing
end

"A `pluto-collab` that an earlier SpaceStation put on PATH: its own script, or its Windows shim. Not a file of that name from anywhere else."
function _is_our_old_command(path::AbstractString)::Bool
    isfile(path) || return false
    text = try read(path, String) catch; return false end
    occursin("pluto-collab — talk to a LIVE SpaceStation server", text) || occursin("SpaceStation.collab_cli_main", text)
end

"""
    ensure_station_installed() -> String | Nothing

Put `station`, and what it tells an agent, next to the `spacestation` app, so that it is on PATH in
every terminal where `spacestation` is (the terminals of a workspace have it in any case, see
`ensure_agent_tools`). The command it replaces, `pluto-collab`, is taken away from there when it is
the one an earlier version installed. Only writes what is missing or changed, and never throws.
"""
function ensure_station_installed()
    isempty(STATION_SCRIPT) && return nothing
    # A server that is being tried out beside the one in use (a development copy) must not replace
    # the command the other one installed: both would then run this one's script.
    get(ENV, "SPACESTATION_KEEP_APP_BIN", "") == "1" && return nothing
    try
        bindir = apps_bin_dir()
        isdir(bindir) || mkpath(bindir)
        for old in ("pluto-collab", "pluto-collab.cmd")
            _is_our_old_command(joinpath(bindir, old)) && rm(joinpath(bindir, old); force=true)
        end
        for (name, text) in agent_tool_files()
            name == "station" || _put_file(joinpath(bindir, name), text)
        end
        if Sys.iswindows()
            # The script is bash and curl. On Windows the same command is a `.cmd` that runs the
            # built-in form (station_cli.jl) with this very Julia and environment, so the name every
            # banner and agent uses works in PowerShell and cmd. The bash file is NOT put beside it:
            # a file without an extension on PATH is what PowerShell finds first, and it answers
            # with "How do you want to open this file?".
            rm(joinpath(bindir, "station"); force=true)
            dest = joinpath(bindir, "station.cmd")
            julia = joinpath(Sys.BINDIR, "julia.exe")
            project = something(Base.active_project(), "")
            _put_file(dest, "@echo off\r\n\"$(julia)\" --startup-file=no --history-file=no --project=\"$(dirname(project))\" -e \"import SpaceStation; exit(SpaceStation.station_cli_main(String.(ARGS), pwd()))\" -- %*\r\n")
            return dest
        end
        dest = joinpath(bindir, "station")
        _put_file(dest, STATION_SCRIPT; executable=true)
        return dest
    catch
        return nothing
    end
end

# --- the block in AGENTS.md / CLAUDE.md, for agents that are not started in a workspace's terminal ---

const _AGENTS_BEGIN = "<!-- SPACESTATION:BEGIN (managed — this block is regenerated by SpaceStation; edit outside it) -->"
const _AGENTS_END = "<!-- SPACESTATION:END -->"
const _LEGACY_AGENTS_BEGIN = "<!-- PLUTOSPACE:BEGIN (managed — this block is regenerated by SpaceStation; edit outside it) -->"
const _LEGACY_AGENTS_END = "<!-- PLUTOSPACE:END -->"

# A few lines, and no more: what an agent needs is in `station guide`, which is always the one for
# the version that is running. A long text here was a copy that went stale in every project it was
# written into, and it was read into the context of every session whether notebooks came up or not.
const _AGENTS_BODY = """
## Pluto notebooks (SpaceStation)

The `.jl` files here that start with `### A Pluto.jl notebook ###` are Pluto notebooks, open live in
SpaceStation. Before you change one, run `station guide` (it is on PATH): it says how the file is
laid out and how to run what you changed (`station run <notebook.jl> --stale`) and see the result.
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
finds `station guide`.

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

# --- what an agent is told, without a file in the workspace --------------------------------------
#
# An agent that is started in a SpaceStation terminal should know where it is from its first
# prompt, and the person should not have to set anything up for that: no MCP server to configure, no
# AGENTS.md written into their project. Three things do it, and they are the same for every agent:
#
#  1. ONE command, `station`, in every terminal of a workspace. It is a small shell script
#     (`bin/station`): starting it costs nothing.
#  2. A BRIEF: a dozen lines that say what this place is and name the command. `station claude`,
#     `station codex` and `station agy` start that agent with the brief in its instructions,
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
- `station` is the command for the rest, and it is on PATH here:
    station context                        what the person is looking at now: the notebook in front, the cell their cursor is in, what they selected. Run it when they say "this cell", "this notebook", "here".
    station new <notebook.jl>              make an empty notebook, opened in their browser
    station open <file>                    open a notebook (or any file) as a tab in their browser
    station show <notebook.jl> --cell <id> bring a cell in front of them, to point at it
    station check <notebook.jl>            after you changed a notebook file: does it still open, and can it run? Runs nothing.
    station status <notebook.jl>           every cell: its id, state (stale, errored, …) and output
    station run <notebook.jl> --stale      run what changed, and what depends on it. Never the whole notebook.
    station output <notebook.jl> --cell <id>   one cell's whole output; `figure` writes its image to a file you can look at (`--png` if you cannot read SVG)
- Before you first write to a notebook file, run `station guide notebook`: its layout has rules (cell markers, the cell order at the end, one definition per cell), and a notebook that breaks them does not open. `station guide` lists what else there is.
- The loop that works: change the file, `station check`, `station run --stale`, read `station status`, and say what came of it.
- `station` talks to a server on this machine (127.0.0.1). If the commands you run are sandboxed without network, it cannot reach it: ask the person for permission to run `station` outside the sandbox. Do not take that for a server that is down, and do not work around it (running the code yourself is not running the notebook they see).
- All of this is how the place works, not how the person wants their notebooks written. Their own instructions (and the way the notebooks here are already written) decide style, structure and what to build.
"""

# For Antigravity, whose sandbox cannot be given this machine's address: said up front, so that a
# `station` command is not run in the sandbox first, to fail there and be run again.
const AGENT_BRIEF_AGY = AGENT_BRIEF * """
- In Antigravity: your sandbox cannot reach this machine's own address, which `station` needs. Run every `station` command outside the sandbox from the first try (with the sandbox bypass), and nothing else outside it for that reason.
"""

const AGENT_GUIDE = Dict{String,String}(
    "index" => """
    SpaceStation: what an agent needs to know. Read a topic when you need it.
    (It says how notebooks and the tools here work. How a notebook should be written, how it is
    organised and what goes in it is the person's to say, and theirs comes first.)

      station guide notebook    the notebook file: cells, their order, how to add, move and remove one
      station guide pluto       how Pluto differs from a script: reactivity, one definition per cell, packages
      station guide run         running what you changed, reading outputs and figures, recovering a dead process
      station guide commands    every command of `station`

    The short of it: a notebook is a plain `.jl` file, changed with ordinary file tools; a change marks
    cells stale; `station check <notebook.jl>` says whether the file is still right;
    `station run <notebook.jl> --stale` runs what changed; `station status <notebook.jl>` shows what
    came of it. `station context` says what the person is looking at, and `station open <file>` puts
    a file in front of them, in their browser.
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
      fresh v4 UUID), the same one everywhere in the file and in `station status`.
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

    `station new <notebook.jl>` makes a correct empty one, and `station id 3` prints three fresh ids
    for cells you add. After EVERY change to a notebook file, run `station check <notebook.jl>`: it
    reads the file without running anything and names each mistake with its cell (a cell missing from
    the order block, an id used twice, a cell that does not parse or holds two expressions, a name
    defined in two cells, cells that need each other in a circle).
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
    - A cell that takes long is run again whenever something it reads changes: what is slow is
      usually kept apart from what is changed often.
    - A first `using` of a package can take minutes (it is installed and compiled). `station run`
      waits for it; that is not a hang.
    """,
    "run" => """
    Running what you changed

    The notebooks here are open in a live server that the person watches in their browser. Changing
    the `.jl` marks the changed cells STALE; nothing runs by itself.

      station status <notebook.jl>            every cell: id, state (STALE, COLD, ERRORED, …), the first lines of its
                                              output (5; `--lines 20` for more)
      station run <notebook.jl> --stale       run what is stale and what depends on it. Waits. Exit 1 when a cell errored.
      station run <notebook.jl> --cell <id>   run these cells (and what depends on them)
      station output <notebook.jl> --cell <id>     one cell's whole output, not cut short
      station figure <notebook.jl> --cell <id> [--png] [--out <file>]   its image, as a file you can look at
      station interrupt <notebook.jl>         stop what is running
      station restart <notebook.jl>           a new process, and everything run again

    - `figure` gives the image as the cell shows it, and Plots.jl shows itself as SVG. If you can look
      at images and not at SVG, add `--png`: the notebook's process draws the cell's value as a PNG
      (Plots.jl and Makie can). The cell must have run in this session.
    - Never run the whole notebook to apply a change: `--stale` runs exactly what needs it.
    - `restart` is only for a process that has DIED ("Process exited", TerminatedWorkerException).
      It costs every computation in the notebook.
    - A notebook that is not open yet is opened by these commands (it appears as a tab in the
      person's browser, behind what they are reading). COLD means its outputs are from an earlier
      session and it has not run in this one: `run --stale` runs what is needed.
    - DISABLED is a cell the person switched off (`disabled = true` in the file), and
      DISABLED-UPSTREAM one that depends on such a cell. Neither runs, and neither is stale: that
      is the notebook as they want it, not something to repair. Do not switch a cell on unasked.
    - Outputs are also kept in `<notebook.jl>.pluto-cache.toml`, readable without a server.
    - Keep outputs light. Every cell's output is sent to the person's browser before it shows the
      first cell, so thirty figure cells that each show a 10 MB image make a notebook that never
      opens. Show a small preview in the cell (under about 1 MB) and save the full figure to a
      file. `status` marks an output over 1 MB with its size, and `status` and `run` say so when
      the outputs add up to more than 20 MB.

    You and the person can work at once. Runs of one notebook wait for each other, so nothing runs
    twice. Changing a cell while it runs is safe: the change stays stale and is applied by the next
    `run --stale`. One thing to know: when the person edits in the browser, the browser saves the
    whole file, and a write of yours in that same instant can be lost; `status` after your change
    shows whether it is there.
    """,
    "commands" => """
    station: every command

      For an agent
        station guide [topic]                       this guide
        station context [--json]                    what the person is looking at: the tab in front, the cell the
                                                    cursor is in (id and code), what is selected, the open tabs
        station claude | codex | agy [args…]        start that agent with the brief of this guide in its instructions
                                                    (Claude Code, Codex, Antigravity)
        station agents                              the agents that can be started so, the person's own among them

      Notebooks
        station new <notebook.jl>                   an empty notebook, opened in the person's browser
        station open <file>                         a notebook, or any file, as a tab in their browser, in front
        station show <notebook.jl> [--cell <id>]    bring it in front of them, at that cell (it is marked for a moment)
        station check <notebook.jl>                 the file's layout and code, checked without running: exit 1 on a problem
        station id [n]                              n fresh cell ids

      Running
        station status <notebook.jl> [--lines <n>] [--json]   per cell: id, state, the first lines of its output
        station run <notebook.jl> --stale | --cell <id>…
        station output <notebook.jl> --cell <id> [--json]
        station figure <notebook.jl> --cell <id> [--png] [--out <file>]
        station interrupt <notebook.jl>
        station restart <notebook.jl>

      Servers
        station notebooks                           the notebooks that are open
        station servers                             the live servers on this machine

    Exit codes: 0 fine, 1 a cell errored or `check` found a problem, 2 no server, not open, or a wrong argument.

    `context`, `new`, `open` and `show` reach the browser tab a terminal is in, so they work in a
    terminal of a SpaceStation workspace. The others work from any terminal on the machine. A
    notebook that is not open yet is opened by `status`, `run` and the like when they are run in its
    workspace's terminal: it appears as a tab, without taking the person away from what they read.
    """,
)

# the same indentation is used for every line of a topic above; it is taken off here
_guide_text(s::AbstractString) = join((startswith(l, "    ") ? l[5:end] : l for l in split(rstrip(s), '\n')), "\n") * "\n"

"What goes beside the `station` script: file name (relative) => its text."
function agent_tool_files()::Vector{Pair{String,String}}
    files = Pair{String,String}["station" => STATION_SCRIPT, joinpath("spacestation-agent", "brief.md") => AGENT_BRIEF,
        # for an agent that takes its instructions from the AGENTS.md of a folder (Antigravity): a folder that holds only that
        joinpath("spacestation-agent", "agy", "AGENTS.md") => AGENT_BRIEF_AGY]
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
    (Sys.iswindows() || isempty(STATION_SCRIPT)) && return nothing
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
                    # What an agent is told is not an agent's to change: a session that is given the folder
                    # (Antigravity is) could otherwise rewrite what the next session reads.
                    chmod(path, occursin("spacestation-agent", name) ? 0o444 : 0o555)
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

"The agents a terminal can be started with, whoever's they are: what the page shows, and what is typed for each (`station <id>`)."
const TERMINAL_AGENTS = ["claude" => "Claude Code", "codex" => "Codex", "agy" => "Antigravity"]


"The file in which a person names agents of their own: lines of `id | name | command with {brief}` (see bin/station)."
user_agents_file() = joinpath(get(ENV, "XDG_CONFIG_HOME", joinpath(user_home(), ".config")), "spacestation", "agents")

"The person's own agents, as `id => (name, command)`, in the order of their file. A line that is not one is passed over."
function user_agents(file::AbstractString=user_agents_file())::Vector{Pair{String,Tuple{String,String}}}
    out = Pair{String,Tuple{String,String}}[]
    isfile(file) || return out
    for line in eachline(file)
        parts = split(replace(line, r"\s*#.*$" => ""), '|'; limit=3)
        length(parts) == 3 || continue
        id, name, command = strip.(parts)
        (occursin(r"^[a-z][a-z0-9-]*$", id) && !isempty(command)) || continue
        any(==(id) ∘ first, TERMINAL_AGENTS) && continue           # the three that are written out are not replaced
        any(==(id) ∘ first, out) || push!(out, String(id) => (String(isempty(name) ? id : name), String(command)))
    end
    out
end

"Every agent a terminal can be started with: the three we know how to start, then the person's own."
terminal_agents()::Vector{Pair{String,String}} = vcat(TERMINAL_AGENTS, [id => name for (id, (name, _)) in user_agents()])
