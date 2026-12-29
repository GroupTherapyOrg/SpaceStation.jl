# station_cli.jl — `station`, where there is no bash: the same commands as `bin/station`, in Julia.
#
# `bin/station` needs bash, curl, sed and awk, which a Windows terminal (PowerShell or cmd) does not
# have. This is the same command over HTTP.jl (already a dependency), so an agent has one surface on
# every system: the same commands, the same arguments, the same exit codes (0 fine · 1 a cell
# errored, or `check` found a problem · 2 no server, not open, bad usage). On Windows `station.cmd`
# (AgentSurface.jl) runs it. It costs a Julia start each time, which the script does not.

import HTTP
import UUIDs: uuid4

# Same rule as the server's `collab_registry_dir` (CollabAPI.jl): SPACESTATION_STATE_HOME first.
function _station_registry_dir()
    base = get(ENV, "SPACESTATION_STATE_HOME", "")
    isempty(base) && (base = get(ENV, "XDG_STATE_HOME", joinpath(homedir(), ".local", "state")))
    joinpath(base, "pluto", "servers")
end

# Flat connection JSON (written by write_collab_registry_file): "key": value | "key": "value".
function _station_cf_field(content::AbstractString, key::AbstractString)::String
    m = match(Regex("\"" * key * "\"\\s*:\\s*\"?([^\",}]*)\"?"), content)
    m === nothing ? "" : strip(String(m.captures[1]))
end

# Candidate live servers from the connection files, newest first. No pid check (there's no portable
# one) — reachability is proven by the HTTP probe each command does anyway.
function _station_candidate_servers()::Vector{Tuple{String,String}}
    dir = _station_registry_dir()
    out = Tuple{String,String}[]
    isdir(dir) || return out
    files = sort(filter(f -> endswith(f, ".json"), readdir(dir; join=true)); by=mtime, rev=true)
    for f in files
        content = try
            read(f, String)
        catch
            continue
        end
        port = _station_cf_field(content, "port")
        isempty(port) && continue
        # Shared HPC homes contain connection files from many compute nodes. A loopback address in
        # a sibling node's file means that sibling, not this machine; probing it here is both slow
        # and can accidentally hit an unrelated local process using the same port.
        node = _station_cf_field(content, "node")
        !isempty(node) && node != gethostname() && continue
        host = _station_cf_field(content, "host")
        host in ("", "0.0.0.0", "*") && (host = "127.0.0.1")
        push!(out, ("http://$host:$port", _station_cf_field(content, "secret")))
    end
    out
end

function _station_get(base, path; query=Dict{String,String}(), readtimeout=30)
    HTTP.get(base * path; query=query, status_exception=false, connect_timeout=4, readtimeout=readtimeout, retry=false)
end
function _station_post(base, path; query=Dict{String,String}(), readtimeout=0)  # 0 = no read timeout: runs block
    HTTP.post(base * path; query=query, status_exception=false, connect_timeout=4, readtimeout=readtimeout, retry=false)
end

"Is a server reachable? (unauthenticated /ping)"
function _station_alive(base)::Bool
    try
        _station_get(base, "/ping"; readtimeout=4).status == 200
    catch
        false
    end
end

# the workspace's own server, when this is one of its terminals
function _station_terminal_server()::Union{Nothing,Tuple{String,String}}
    p = get(ENV, "SPACESTATION_PORT", get(ENV, "PLUTOSPACE_PORT", ""))
    s = get(ENV, "SPACESTATION_SECRET", get(ENV, "PLUTOSPACE_SECRET", ""))
    (isempty(p) || isempty(s)) ? nothing : ("http://127.0.0.1:$p", s)
end

# The server that has `nb_abspath` open → (base, secret). Fast path: the integrated-terminal env.
function _station_find_server(nb_abspath::String)
    candidates = Tuple{String,String}[]
    here = _station_terminal_server()
    here === nothing || push!(candidates, here)
    append!(candidates, _station_candidate_servers())
    for (base, secret) in candidates
        r = try
            _station_get(base, "/api/v1/notebook"; query=Dict("path" => nb_abspath, "format" => "text", "secret" => secret), readtimeout=6)
        catch
            continue
        end
        r.status == 200 && return (base, secret)
    end
    nothing
end

_station_abspath(p, cwd) = isabspath(p) ? normpath(p) : normpath(joinpath(cwd, p))

_station_in_terminal() = all(k -> !isempty(get(ENV, k, "")), ("SPACESTATION_HUB_PORT", "SPACESTATION_HUB_SECRET", "SPACESTATION_TERMINAL"))

"""
A request to the server that owns this terminal and the page around it (`open`, `show`, `context`
reach the browser tab the person is in through it). Prints the answer to `io`; the exit code.
"""
function _station_hub(method::String, path::String, query::Dict{String,String}; io::IO=stdout)::Int
    if !_station_in_terminal()
        println(stderr, "station: this is not a terminal of a SpaceStation workspace: open one there (the terminal button of the workspace) and run it in that")
        return 2
    end
    query = merge(query, Dict("tid" => ENV["SPACESTATION_TERMINAL"], "secret" => ENV["SPACESTATION_HUB_SECRET"]))
    base = "http://127.0.0.1:$(ENV["SPACESTATION_HUB_PORT"])"
    r = try
        method == "GET" ? _station_get(base, path; query) : _station_post(base, path; query, readtimeout=150)
    catch
        println(stderr, "station: the server does not answer")
        return 2
    end
    body = String(r.body)
    if 200 <= r.status < 300
        print(io, body)
        return 0
    end
    print(stderr, replace(body, r"^error: " => ""))
    2
end

# The server that has the notebook open. One that is not open yet is opened, when this is a terminal
# of its workspace: as a tab in the person's browser, behind what they are looking at.
function _station_require_server(nb, cwd)
    nbp = _station_abspath(nb, cwd)
    isfile(nbp) || (println(stderr, "station: no such file: $nb"); exit(2))
    found = _station_find_server(nbp)
    if found === nothing && _station_in_terminal()
        _station_hub("POST", "/api/v1/agent/open", Dict("path" => nbp, "new" => "0", "focus" => "0"); io=stderr) == 0 || exit(2)
        found = _station_find_server(nbp)
    end
    if found === nothing
        println(stderr, "station: no live SpaceStation server has '$nb' open.")
        println(stderr, "open its folder in SpaceStation and run this in a terminal there, or:  spacestation \"$nb\"")
        exit(2)
    end
    (found[1], found[2], nbp)
end

const _STATION_HELP = """
station — the command of a SpaceStation workspace

  For an agent
    station guide [topic]                       what an agent needs to know here (no server needed)
    station context [--json]                    what the person is looking at: the tab in front, the cell
                                                the cursor is in, what is selected, the open tabs
    station claude | codex | agy [args…]        start that agent already knowing this workspace
                                                (Claude Code, Codex, Antigravity)
    station agents                              the agents that can be started so, yours among them

  Notebooks
    station new <notebook.jl>                   an empty notebook, opened in the person's browser
    station open <file>                         a notebook, or any file, as a tab in their browser
    station show <notebook.jl> [--cell <id>]    bring it in front of them, at that cell
    station check <notebook.jl>                 is the file a notebook that opens and can run? Runs nothing.
    station id [n]                              n fresh cell ids (default 1)

  Running
    station status <notebook.jl> [--json]       every cell: id, state (STALE, COLD, ERRORED, …), output digest
                       [--lines <n>]            with up to n lines of each output (default 5)
    station run <notebook.jl> --stale           run what changed and what depends on it
    station run <notebook.jl> --cell <id>…      run these cells
    station output <notebook.jl> --cell <id> [--json]     one cell's whole output
    station figure <notebook.jl> --cell <id> [--out <f>]  one cell's image, as a file
                       [--png]                  as a PNG, whatever the cell shows it as (SVG, …)
    station interrupt <notebook.jl>             stop what is running
    station restart <notebook.jl> [--json]      a new process, everything run again (only for a dead one)

  Servers
    station notebooks                           the notebooks that are open, on every live server
    station servers                             the live SpaceStation servers on this machine

Exit codes: 0 fine · 1 a cell errored, or `check` found a problem · 2 no server, not open, bad usage
"""

# Parse `--cell <id>` (repeatable), `--json`, `--out <f>`, `--stale`, `--lines <n>`, `--png` out of a tail arg list.
function _station_flags(rest::Vector{String})
    fmt = "text"; cells = String[]; out = ""; stale = false; lines = 0; png = false; i = 1
    while i <= length(rest)
        a = rest[i]
        if a == "--json"; fmt = "json"
        elseif a == "--stale"; stale = true
        elseif a == "--png"; png = true
        elseif a == "--lines"
            i += 1
            lines = i <= length(rest) ? something(tryparse(Int, rest[i]), 0) : 0
            1 <= lines <= 9999 || (println(stderr, "station: --lines needs a number from 1 to 9999"); exit(2))
        elseif a == "--cell"; i += 1; i <= length(rest) && push!(cells, rest[i])
        elseif a == "--out"; i += 1; i <= length(rest) && (out = rest[i])
        else
            println(stderr, "station: unknown argument: $a"); exit(2)
        end
        i += 1
    end
    (; fmt, cells, out, stale, lines, png)
end

_station_errored(r) = something(tryparse(Int,
    HTTP.header(r, "X-SpaceStation-Cells-Errored", HTTP.header(r, "X-Pluto-Cells-Errored", "0"))), 0)

# What an agent may run without asking, where its program lets us say so: the commands of `station`
# that only read and show. Running code (`run`, `restart`, `interrupt`) and writing files (`new`,
# `figure`) stay the person's to allow.
const STATION_OUTSIDE = """{"sandbox":{"excludedCommands":["station","station *"]}}"""
const AGY_READS = """{"permissions":{"allow":["command(station guide)","command(station context)","command(station check)","command(station id)","command(station status)","command(station output)","command(station open)","command(station show)","command(station notebooks)","command(station servers)","command(station help)","command(station agents)"]}}"""
const STATION_READS = "Bash(station guide*),Bash(station context*),Bash(station check *),Bash(station id*),Bash(station status *),Bash(station output *),Bash(station open *),Bash(station show *),Bash(station notebooks*),Bash(station servers*),Bash(station help*)"

"""
The arguments that let Codex's sandbox reach this machine's own address (where the workspace's
server is) and nothing more, for one session; none when there is nothing to add or it is not ours
to add. The reasons, and the same rule, are in `bin/station` (`codex_reach`).
"""
function codex_reach(rest::Vector{String}; config_files=[joinpath(get(ENV, "CODEX_HOME", joinpath(homedir(), ".codex")), "config.toml"), joinpath(".codex", "config.toml")])::Vector{String}
    get(ENV, "STATION_CODEX_SANDBOX", "") == "keep" && return String[]
    theirs(a) = a in ("-s", "--sandbox", "-P", "--permission-profile", "--full-auto", "--dangerously-bypass-approvals-and-sandbox") ||
        any(p -> startswith(a, p), ("--sandbox=", "--permission-profile=", "sandbox_mode=", "sandbox_workspace_write.", "default_permissions=", "permissions."))
    any(theirs, rest) && return String[]
    function setting(key)
        value = ""
        for file in config_files
            isfile(file) || continue
            for line in eachline(file)
                m = match(Regex("^\\s*" * key * "\\s*=\\s*\"([^\"]*)\""), line)
                m === nothing || (value = String(m.captures[1]))
            end
        end
        value
    end
    loopback = "{ \"127.0.0.1\" = \"allow\" }"
    mode = setting("sandbox_mode")
    if !isempty(mode)
        mode == "workspace-write" || return String[]
        return ["-c", "sandbox_workspace_write.network_access=true", "-c", "features.network_proxy.enabled=true", "-c", "features.network_proxy.domains=" * loopback]
    end
    base = setting("default_permissions")
    isempty(base) && (base = ":workspace")
    base in (":workspace", ":read-only") || return String[]
    ["-c", "default_permissions=\"spacestation\"", "-c", "permissions.spacestation.extends=\"$(base)\"",
     "-c", "permissions.spacestation.network.enabled=true", "-c", "permissions.spacestation.network.domains=" * loopback, "-c", "features.network_proxy=true"]
end

"""
The command line that starts `agent` with the brief in its instructions, as the script does. `brief`
is the file that holds the brief. `nothing` when the agent is not installed.
"""
function station_agent_command(agent::AbstractString, rest::Vector{String}, brief::AbstractString)::Union{Nothing,Cmd}
    program = Sys.which(String(first(split(agent))))
    program === nothing && return nothing
    if agent == "claude"
        # its own subcommands are not sessions: nothing to tell them
        (!isempty(rest) && rest[1] in ("mcp", "plugin", "plugins", "update", "doctor", "install", "auth", "setup-token", "agents", "config", "migrate-installer")) && return `$program $rest`
        # (what it may run without asking: the commands that read and show; see bin/station)
        # and, where their Claude Code sandbox is on, `station` is a command that runs outside it
        own_settings = any(a -> a == "--settings" || startswith(a, "--settings="), rest)
        `$program $(own_settings ? String[] : ["--settings", STATION_OUTSIDE]) --allowedTools $STATION_READS --append-system-prompt-file $brief $rest`
    elseif agent == "codex"
        # the value is TOML: a basic string
        text = "\"" * replace(AGENT_BRIEF, "\\" => "\\\\", "\"" => "\\\"", "\n" => "\\n") * "\""
        `$program $(codex_reach(rest)) -c $("developer_instructions=" * text) $rest`
    elseif agent == "agy"
        (!isempty(rest) && rest[1] in ("acp", "agent", "agents", "changelog", "conversations", "help", "install", "mcp", "mic-serve", "models", "plugin", "plugins", "remote-control", "update")) && return `$program $rest`
        # Antigravity reads AGENTS.md from every folder of its workspace: the brief is the AGENTS.md
        # of a folder of ours, added for the session
        own_settings = any(a -> a == "--settings" || startswith(a, "--settings="), rest)
        `$program $(own_settings ? String[] : ["--settings", AGY_READS]) --add-dir $(dirname(brief)) $rest`
    else
        # one of the person's own: `id | name | command with {brief}` (AgentSurface.jl, bin/station)
        words = [w == "{brief}" ? String(brief) : w == "{brief_text}" ? AGENT_BRIEF : String(w) for w in split(agent)]
        `$words $rest`
    end
end

"""
    station_cli_main(args, cwd) -> Int

`station …`, in Julia. `args` is the command and its arguments; `cwd` is the user's working directory
(for resolving relative paths). Returns the process exit code.
"""
function station_cli_main(args::Vector{String}, cwd::String)::Int
    (isempty(args) || args[1] in ("help", "--help", "-h")) && (print(_STATION_HELP); return 0)
    cmd = args[1]

    if cmd == "guide"
        topic = length(args) >= 2 ? args[2] : "index"
        haskey(AGENT_GUIDE, topic) || (println(stderr, "station: no such topic: $topic  (try: station guide)"); return 2)
        print(_guide_text(AGENT_GUIDE[topic]))
        return 0

    elseif cmd == "context"
        return _station_hub("GET", "/api/v1/agent/context", Dict("format" => ("--json" in args ? "json" : "text")))

    elseif cmd == "new"
        length(args) == 2 || (println(stderr, "station: usage: station new <notebook.jl>"); return 2)
        return _station_hub("POST", "/api/v1/agent/open", Dict("path" => _station_abspath(args[2], cwd), "new" => "1"))

    elseif cmd in ("open", "show")
        length(args) >= 2 || (println(stderr, "station: usage: station $cmd <file> [--cell <id>]"); return 2)
        target = _station_abspath(args[2], cwd)
        isfile(target) || (println(stderr, "station: no such file: $(args[2])"); return 2)
        f = _station_flags(args[3:end])
        return _station_hub("POST", "/api/v1/agent/open", Dict("path" => target, "new" => "0", "focus" => "1", "cell" => (isempty(f.cells) ? "" : f.cells[1])))

    elseif cmd == "check"
        length(args) == 2 || (println(stderr, "station: usage: station check <notebook.jl>"); return 2)
        target = _station_abspath(args[2], cwd)
        isfile(target) || (println(stderr, "station: no such file: $(args[2])"); return 2)
        # this very code is what a server would run: no server is needed here
        ok, report = check_notebook_file(target)
        print(report)
        return ok ? 0 : 1

    elseif cmd == "id"
        n = length(args) >= 2 ? tryparse(Int, args[2]) : 1
        (n === nothing || n < 0) && (println(stderr, "station: usage: station id [how many]"); return 2)
        foreach(_ -> println(uuid4()), 1:n)
        return 0

    elseif cmd == "agents"
        for (id, name) in TERMINAL_AGENTS
            println(rpad(id, 10), " ", rpad(name, 18), " station ", id, Sys.which(id) === nothing ? "  (not installed)" : "")
        end
        for (id, (name, command)) in user_agents()
            println(rpad(id, 10), " ", rpad(name, 18), " station ", id, Sys.which(String(first(split(command)))) === nothing ? "  (not installed)" : "", "   [yours: ", command, "]")
        end
        return 0

    elseif cmd in ("claude", "codex", "agy") || any(==(cmd) ∘ first, user_agents())
        # the brief as a file, named AGENTS.md in a folder of its own (what Antigravity is given)
        folder = mktempdir()
        brief = joinpath(folder, "AGENTS.md")
        write(brief, cmd == "agy" ? AGENT_BRIEF_AGY : AGENT_BRIEF)
        own = findfirst(==(cmd) ∘ first, user_agents())
        command = own === nothing ? station_agent_command(cmd, args[2:end], brief) :
                  (Sys.which(String(first(split(user_agents()[own][2][2])))) === nothing ? nothing : station_agent_command(user_agents()[own][2][2], args[2:end], brief))
        command === nothing && (println(stderr, "station: $cmd is not installed here (it is not on PATH)"); return 127)
        process = Base.run(ignorestatus(command))
        rm(folder; force=true, recursive=true)
        return process.exitcode

    elseif cmd == "servers"
        for (base, _) in _station_candidate_servers()
            _station_alive(base) && println(base)
        end
        return 0

    elseif cmd == "notebooks"
        for (base, secret) in _station_candidate_servers()
            _station_alive(base) || continue
            println("# ", base)
            r = try
                _station_get(base, "/api/v1/notebooks"; query=Dict("format" => "text", "secret" => secret))
            catch
                continue
            end
            r.status == 200 && print(String(r.body))
        end
        return 0
    end

    cmd in ("status", "output", "figure", "run", "interrupt", "restart") ||
        (println(stderr, "station: no such command: $cmd"); print(stderr, _STATION_HELP); return 2)

    # everything below needs <notebook.jl> as args[2]
    length(args) >= 2 || (println(stderr, "station: usage: station $cmd <notebook.jl> …"); return 2)
    base, secret, nbp = _station_require_server(args[2], cwd)
    f = _station_flags(args[3:end])
    (f.lines > 0 && cmd != "status") && (println(stderr, "station: --lines is for status"); return 2)
    (f.png && cmd != "figure") && (println(stderr, "station: --png is for figure"); return 2)

    if cmd == "status"
        (!isempty(f.cells) || !isempty(f.out) || f.stale) &&
            (println(stderr, "station: status only accepts --lines <n> and --json"); return 2)
        r = _station_get(base, "/api/v1/notebook"; query=Dict("path" => nbp, "format" => f.fmt, "lines" => string(f.lines > 0 ? f.lines : DIGEST_LINES), "secret" => secret))
        r.status == 200 || (println(stderr, "request failed ($(r.status))"); return 2)
        print(String(r.body)); return 0

    elseif cmd == "output"
        length(f.cells) == 1 && isempty(f.out) && !f.stale ||
            (println(stderr, "station: output needs exactly one --cell <id> and optional --json"); return 2)
        r = _station_get(base, "/api/v1/notebook/cell"; query=Dict("path" => nbp, "cell" => f.cells[1], "format" => f.fmt, "secret" => secret))
        r.status == 200 || (print(stderr, String(r.body)); return 2)
        print(String(r.body)); return 0

    elseif cmd == "figure"
        length(f.cells) == 1 && !f.stale ||
            (println(stderr, "station: figure needs exactly one --cell <id>, and optional --png and --out <file>"); return 2)
        r = _station_get(base, "/api/v1/notebook/figure"; query=Dict("path" => nbp, "cell" => f.cells[1], "as" => (f.png ? "png" : "shown"), "secret" => secret), readtimeout=0) # (a PNG waits for a cell that is running)
        if r.status != 200
            print(stderr, String(r.body)); return 2
        end
        out = f.out
        if isempty(out)
            ct = lowercase(HTTP.header(r, "Content-Type", ""))
            ext = occursin("png", ct) ? "png" : occursin("jpeg", ct) ? "jpg" : occursin("svg", ct) ? "svg" : occursin("gif", ct) ? "gif" : "img"
            # not into the person's folder: a figure fetched to be looked at is not a file of the project
            out = joinpath(mkpath(joinpath(tempdir(), "station-figures")), "$(splitext(basename(nbp))[1])-$(first(f.cells[1], 8)).$ext")
        end
        write(out, r.body)
        println("wrote $out"); return 0

    elseif cmd == "run"
        isempty(f.out) && xor(f.stale, !isempty(f.cells)) ||
            (println(stderr, "station: choose exactly one of --stale or --cell <id>"); return 2)
        query = Dict("path" => nbp, "format" => f.fmt, "secret" => secret)
        f.stale ? (query["stale"] = "true") : (query["cells"] = join(f.cells, ","))
        r = _station_post(base, "/api/v1/notebook/run"; query=query)
        r.status == 200 || (println(stderr, "request failed ($(r.status))"); return 2)
        f.fmt == "text" && print(String(r.body))
        return _station_errored(r) > 0 ? 1 : 0

    elseif cmd == "interrupt"
        (!isempty(f.cells) || !isempty(f.out) || f.stale || f.fmt != "text") &&
            (println(stderr, "station: interrupt does not accept additional options"); return 2)
        r = _station_post(base, "/api/v1/notebook/interrupt"; query=Dict("path" => nbp, "format" => "text", "secret" => secret), readtimeout=30)
        r.status == 200 || (println(stderr, "request failed ($(r.status))"); return 2)
        print(String(r.body)); return 0

    else # restart
        (!isempty(f.cells) || !isempty(f.out) || f.stale) &&
            (println(stderr, "station: restart only accepts --json"); return 2)
        r = _station_post(base, "/api/v1/notebook/restart"; query=Dict("path" => nbp, "format" => f.fmt, "secret" => secret))
        r.status == 200 || (println(stderr, "request failed ($(r.status))"); return 2)
        f.fmt == "text" && print(String(r.body))
        return _station_errored(r) > 0 ? 1 : 0
    end
end
