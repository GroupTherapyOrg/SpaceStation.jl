using Test
import SpaceStation as Pluto
import UUIDs

# `station`: the one command of a workspace (bin/station, src/station_cli.jl, src/AgentSurface.jl),
# what an agent is told through it, and the check it makes of a notebook file. What it does in a
# browser (a tab at once, what is in front, a run behind it) is the shell walkthrough.

const STATION_COMMANDS = ["guide", "context", "claude", "codex", "agy", "agents", "new", "open", "show", "check", "id",
    "status", "run", "output", "figure", "interrupt", "restart", "notebooks", "servers"]

station_notebook_text(cells::Vector{Pair{String,String}}; order=first.(cells), packages::Bool=false) = string(
    "### A Pluto.jl notebook ###\n# v0.20.4\n\nusing Markdown\nusing InteractiveUtils\n\n",
    join(("# ╔═╡ $(id)\n$(code)\n\n" for (id, code) in cells)),
    packages ? "# ╔═╡ 00000000-0000-0000-0000-000000000001\nPLUTO_PROJECT_TOML_CONTENTS = \"\"\"\n[deps]\n\"\"\"\n\n# ╔═╡ 00000000-0000-0000-0000-000000000002\nPLUTO_MANIFEST_TOML_CONTENTS = \"\"\"\n[deps]\n\"\"\"\n\n" : "",
    "# ╔═╡ Cell order:\n",
    join(("# ╠═$(id)\n" for id in order)),
    packages ? "# ╟─00000000-0000-0000-0000-000000000001\n# ╟─00000000-0000-0000-0000-000000000002\n" : "",
)

@testset "station: one command, and the same one everywhere" begin
    # (line ends as the script has them: a checkout on Windows may have given it that system's)
    script = replace(Pluto.STATION_SCRIPT, "\r\n" => "\n")
    @test startswith(script, "#!/usr/bin/env bash")
    # every command is in the script, in the built-in form for Windows, in both of their helps, and in the guide
    guide = Pluto._guide_text(Pluto.AGENT_GUIDE["commands"])
    for command in STATION_COMMANDS
        @test occursin(Regex("^    (?:[a-z|]+\\|)?$(command)(?:\\|[a-z|]+)?\\)\$", "m"), script)   # a `case` label
        @test occursin("station $(command)", Pluto._STATION_HELP) || occursin(Regex("\\b$(command)\\b"), Pluto._STATION_HELP)
        @test occursin(Regex("\\b$(command)\\b"), guide)
    end
    # the command that was is nowhere in what an agent or a person is told
    told = string(Pluto.AGENT_BRIEF, join(values(Pluto.AGENT_GUIDE)), Pluto._STATION_HELP, Pluto._agents_block())
    @test !occursin("pluto-collab", told)
    @test !occursin("spacestation collab", told)
    @test !occursin("{{", told)
    # the brief is short (it is in an agent's instructions for the whole session) and names what it must
    @test length(Pluto.AGENT_BRIEF) < 2600
    for needed in ("station context", "station new", "station open", "station check", "station run", "station guide notebook")
        @test occursin(needed, Pluto.AGENT_BRIEF)
    end
    @test sort(collect(keys(Pluto.AGENT_GUIDE))) == ["commands", "index", "notebook", "pluto", "run"]

    # the built-in form: what needs no server
    @test Pluto.station_cli_main(["help"], pwd()) == 0
    out = mktemp() do path, io
        redirect_stdout(() -> Pluto.station_cli_main(["id", "3"], pwd()), io)
        close(io)
        readlines(path)
    end
    @test length(out) == 3 && allunique(out) && all(l -> tryparse(UUIDs.UUID, l) !== nothing, out)
    @test Pluto.station_cli_main(["guide", "no-such-topic"], pwd()) == 2
    @test Pluto.station_cli_main(["no-such-command"], pwd()) == 2

    # `spacestation collab …` is said to be `station`, and does nothing
    @test Pluto.main(["collab", "status", "x.jl"]) == 2
end

@testset "station: what an agent is started with" begin
    brief = "/somewhere/brief.md"
    fake = mktempdir()
    for name in ("claude", "codex", "agy", "mine")
        path = joinpath(fake, Sys.iswindows() ? name * ".exe" : name)
        write(path, "")
        Sys.iswindows() || chmod(path, 0o755)
    end
    withenv("PATH" => fake) do
        claude = Pluto.station_agent_command("claude", String[], brief)
        @test claude.exec[2:end] == ["--settings", Pluto.STATION_OUTSIDE, "--allowedTools", Pluto.STATION_READS, "--append-system-prompt-file", brief]
        # where their Claude Code sandbox is on, `station` runs outside it; it turns no sandbox on, and gives way to settings of theirs
        @test occursin("\"excludedCommands\":[\"station\",\"station *\"]", Pluto.STATION_OUTSIDE) && !occursin("enabled", Pluto.STATION_OUTSIDE)
        @test !("--settings" in Pluto.station_agent_command("claude", ["--settings=mine.json"], brief).exec[2:end-1])
        @test occursin("STATION_OUTSIDE='$(Pluto.STATION_OUTSIDE)'", Pluto.STATION_SCRIPT) && occursin("AGY_READS='$(Pluto.AGY_READS)'", Pluto.STATION_SCRIPT)
        # what it may run unasked reads and shows; what runs code or writes a file is not in it
        @test all(v -> occursin("Bash(station $(v)", Pluto.STATION_READS), ("guide", "context", "check", "status", "output", "open", "show"))
        @test !any(v -> occursin("station $(v)", Pluto.STATION_READS), ("run", "restart", "interrupt", "new", "figure", "claude", "codex"))
        @test occursin("STATION_READS=\"$(Pluto.STATION_READS)\"", Pluto.STATION_SCRIPT)          # the script's is the same list
        @test Pluto.station_agent_command("claude", ["--model", "x"], brief).exec[end-1:end] == ["--model", "x"]
        @test Pluto.station_agent_command("claude", ["mcp", "list"], brief).exec[2:end] == ["mcp", "list"]   # not a session: told nothing
        codex = withenv("CODEX_HOME" => mktempdir()) do
            Pluto.station_agent_command("codex", ["resume"], brief)
        end
        told = findfirst(startswith("developer_instructions="), codex.exec)
        @test told !== nothing && codex.exec[told-1] == "-c" && startswith(codex.exec[told], "developer_instructions=\"You are in a terminal of SpaceStation")
        @test !occursin('\n', codex.exec[told]) && endswith(codex.exec[told], "\"") && codex.exec[end] == "resume"
        agy = Pluto.station_agent_command("agy", ["--model", "m"], joinpath("/somewhere", "agy", "AGENTS.md"))
        @test agy.exec[2:end] == ["--settings", Pluto.AGY_READS, "--add-dir", joinpath("/somewhere", "agy"), "--model", "m"]   # the brief, as the AGENTS.md of a folder added for the session
        @test !occursin("station run", Pluto.AGY_READS) && !occursin("command(station)\"", Pluto.AGY_READS) && occursin("command(station status)", Pluto.AGY_READS)
        @test occursin("outside the sandbox from the first try", Pluto.AGENT_BRIEF_AGY) && startswith(Pluto.AGENT_BRIEF_AGY, Pluto.AGENT_BRIEF)
        @test Pluto.station_agent_command("agy", ["models"], brief).exec[2:end] == ["models"]
    end
    withenv("PATH" => mktempdir()) do
        @test Pluto.station_agent_command("claude", String[], brief) === nothing                              # not installed
    end

    # the menu: the three we know how to start, and the person's own
    config = mktempdir()
    mkpath(joinpath(config, "spacestation"))
    write(joinpath(config, "spacestation", "agents"), """
        # mine
        mine | My Agent | mine --read {brief} --say {brief_text}
        claude | Not Claude | something-else        # one of ours is not replaced
        Bad Id | x | y
        half a line
        """)
    lock(() -> (Pluto._user_env_cache[] = nothing), Pluto._user_env_lock)
    withenv("XDG_CONFIG_HOME" => config, "PATH" => fake, "SPACESTATION_USER_ENV_FILE" => nothing) do
        @test Pluto.user_agents() == ["mine" => ("My Agent", "mine --read {brief} --say {brief_text}")]
        @test Pluto.terminal_agents() == ["claude" => "Claude Code", "codex" => "Codex", "agy" => "Antigravity", "mine" => "My Agent"]
        own = Pluto.station_agent_command("mine --read {brief} --say {brief_text}", ["now"], brief)
        @test own.exec[2:end] == ["--read", brief, "--say", Pluto.AGENT_BRIEF, "now"]
    end
    withenv("XDG_CONFIG_HOME" => mktempdir(), "PATH" => mktempdir(), "SPACESTATION_USER_ENV_FILE" => nothing) do
        @test Pluto.terminal_agents() == ["claude" => "Claude Code", "codex" => "Codex", "agy" => "Antigravity"]   # always offered: a missing one says how to get it
    end
end

# Codex runs a session's commands in a sandbox without network, this machine's own address
# included: `station` could not reach the workspace's server from it. A session started through
# `station codex` is given the least that mends it, and only where that is ours to give.
@testset "station codex: its sandbox may reach this machine, and no more is changed" begin
    home = mktempdir()
    config = joinpath(home, "config.toml")
    reach(rest=String[]) = Pluto.codex_reach(rest; config_files=[config])
    profile = reach()
    # as the person has it (the default: their workspace), plus one address
    @test "default_permissions=\"spacestation\"" in profile && "permissions.spacestation.extends=\":workspace\"" in profile
    @test "permissions.spacestation.network.domains={ \"127.0.0.1\" = \"allow\" }" in profile
    @test "features.network_proxy=true" in profile                       # without it "network on" is ALL of the network
    @test !any(a -> occursin("danger", a) || occursin("\"*\"", a) || occursin("network_access=true", a), profile)
    write(config, "model = \"x\"\ndefault_permissions = \":read-only\"\n")
    @test "permissions.spacestation.extends=\":read-only\"" in reach()    # a stricter one stays the base
    write(config, "default_permissions = \"mine\"\n")
    @test isempty(reach())                                                # a profile of their own making: not ours to add to
    write(config, "default_permissions = \":danger-full-access\"\n")
    @test isempty(reach())                                                # no sandbox to reach out of
    # the older settings
    write(config, "sandbox_mode = \"workspace-write\"\n")
    legacy = reach()
    @test "sandbox_workspace_write.network_access=true" in legacy && "features.network_proxy.enabled=true" in legacy
    @test "features.network_proxy.domains={ \"127.0.0.1\" = \"allow\" }" in legacy && !any(startswith("default_permissions"), legacy)
    write(config, "sandbox_mode = \"read-only\"\n")
    @test isempty(reach())
    # what the person said for this session stands
    rm(config)
    for theirs in (["-s", "read-only"], ["--sandbox=workspace-write"], ["-P", "mine"], ["-c", "sandbox_mode=read-only"], ["-c", "default_permissions=\"x\""], ["--full-auto"])
        @test isempty(reach(theirs))
    end
    withenv("STATION_CODEX_SANDBOX" => "keep") do
        @test isempty(reach())
    end
    @test !isempty(reach(["resume", "--last"]))
    # the script's rule is the same one
    if !Sys.iswindows()
        script = joinpath(mktempdir(), "station")
        write(script, Pluto.STATION_SCRIPT)
        probe = """. /dev/stdin <<'SRC'\n$(match(r"CODEX_REACH=\(\)\ncodex_reach\(\) \{.*?\n\}\n"s, Pluto.STATION_SCRIPT).match)SRC\ncodex_reach "\$@"; printf '%s\\n' \${CODEX_REACH[@]+"\${CODEX_REACH[@]}"}"""
        from_script(rest, text) = (text === nothing ? rm(config; force=true) : write(config, text); cd(mktempdir()) do
            withenv("CODEX_HOME" => home, "STATION_CODEX_SANDBOX" => nothing) do
                filter(a -> a != "-c" && !isempty(a), readlines(`bash -c $probe station-probe $rest`))
            end
        end)
        for (rest, text) in ((String[], nothing), (String[], "default_permissions = \":read-only\"\n"), (String[], "default_permissions = \"mine\"\n"),
                             (String[], "sandbox_mode = \"workspace-write\"\n"), (["-s", "read-only"], nothing), (["-c", "sandbox_mode=read-only"], nothing))
            text === nothing ? rm(config; force=true) : write(config, text)
            @test from_script(rest, text) == filter(!=("-c"), reach(rest))
        end
    end
end

@testset "station: where it is put, and that the command before it is taken away" begin
    state = mktempdir()
    withenv("XDG_STATE_HOME" => state, "SPACESTATION_STATE_HOME" => nothing) do
        Pluto._AGENT_TOOLS_DIR[] = nothing
        dir = Pluto.ensure_agent_tools()
        if Sys.iswindows()
            @test dir === nothing
        else
            @test startswith(dir, state) && isfile(joinpath(dir, ".complete"))
            @test read(joinpath(dir, "station"), String) == Pluto.STATION_SCRIPT
            @test Sys.isexecutable(joinpath(dir, "station"))
            @test !ispath(joinpath(dir, "pluto-collab"))
            @test read(joinpath(dir, "spacestation-agent", "brief.md"), String) == Pluto.AGENT_BRIEF
            @test sort(readdir(joinpath(dir, "spacestation-agent", "guide"))) == ["commands.md", "index.md", "notebook.md", "pluto.md", "run.md"]
            # the folder an agent is given whole (Antigravity) holds the brief as its AGENTS.md, and nothing else
            @test readdir(joinpath(dir, "spacestation-agent", "agy")) == ["AGENTS.md"]
            @test read(joinpath(dir, "spacestation-agent", "agy", "AGENTS.md"), String) == Pluto.AGENT_BRIEF_AGY
            @test uperm(joinpath(dir, "spacestation-agent", "agy", "AGENTS.md")) & 0x02 == 0                # not an agent's to change
            @test Pluto.ensure_agent_tools() == dir                       # the same one again
            # the script reads its guide from beside itself, with no server
            @test occursin("Cell order", read(`$(joinpath(dir, "station")) guide notebook`, String))
            @test !success(pipeline(`$(joinpath(dir, "station")) guide nothing-of-the-kind`; stderr=devnull))
            @test length(readlines(`$(joinpath(dir, "station")) id 4`)) == 4
            @test success(`$(joinpath(dir, "station")) help`)
            # outside a workspace's terminal, the commands that reach a browser tab say so, and do not hang
            answer = withenv("SPACESTATION_HUB_PORT" => nothing, "SPACESTATION_HUB_SECRET" => nothing, "SPACESTATION_TERMINAL" => nothing) do
                said = IOBuffer()
                run(pipeline(ignorestatus(`$(joinpath(dir, "station")) context`); stdout=devnull, stderr=said))
                String(take!(said))
            end
            @test occursin("not a terminal of a SpaceStation workspace", answer)
        end
        Pluto._AGENT_TOOLS_DIR[] = nothing
    end

    # A connection file is only cleared away when its server's process is KNOWN to be gone. In an
    # agent's sandbox no process can be signalled or listed: live servers looked dead from in there,
    # and their files were deleted.
    if !Sys.iswindows()
        registry = mktempdir()
        servers = joinpath(registry, "pluto", "servers")
        mkpath(servers)
        record(pid) = """{"pid": $(pid), "port": 59999, "host": "127.0.0.1", "secret": "s", "node": "$(gethostname())"}"""
        script = joinpath(mktempdir(), "station")
        write(script, Pluto.STATION_SCRIPT)
        ended = run(`sleep 30`; wait=false)                               # a process that has ended: its id is nobody's
        gone_pid = getpid(ended)
        kill(ended); wait(ended)
        dead, ours = joinpath(servers, "dead-59999.json"), joinpath(servers, "ours-59998.json")
        # where processes cannot be seen (a `ps` that is refused), nothing is judged, and nothing is deleted
        blind = mktempdir()
        write(joinpath(blind, "ps"), "#!/bin/sh\nexit 1\n"); chmod(joinpath(blind, "ps"), 0o755)
        write(dead, record(gone_pid)); write(ours, record(getpid()))
        withenv("XDG_STATE_HOME" => registry, "SPACESTATION_STATE_HOME" => nothing, "PATH" => blind * ":" * ENV["PATH"]) do
            run(pipeline(ignorestatus(`bash $script servers`); stdout=devnull, stderr=devnull))
        end
        @test isfile(dead) && isfile(ours)
        # where they can, the one whose process is gone is cleared, and the live one is kept
        withenv("XDG_STATE_HOME" => registry, "SPACESTATION_STATE_HOME" => nothing) do
            run(pipeline(ignorestatus(`bash $script servers`); stdout=devnull, stderr=devnull))
        end
        @test !isfile(dead) && isfile(ours)
    end

    # beside `spacestation`: a depot of our own, so that nothing of this machine's is written
    depot = mktempdir()
    bin = joinpath(depot, "bin")
    mkpath(bin)
    ours_old = joinpath(bin, "pluto-collab")
    write(ours_old, "#!/usr/bin/env bash\n# pluto-collab — talk to a LIVE SpaceStation server from any terminal.\n")
    someone_elses = joinpath(bin, "pluto-collab.cmd")
    write(someone_elses, "@echo off\r\necho a file of that name that is not ours\r\n")
    pushfirst!(DEPOT_PATH, depot)
    try
        @test Pluto._is_our_old_command(ours_old) && !Pluto._is_our_old_command(someone_elses)
        withenv("SPACESTATION_KEEP_APP_BIN" => "1") do
            @test Pluto.ensure_station_installed() === nothing
            @test isfile(ours_old)                                        # a development server leaves the place alone
        end
        withenv("SPACESTATION_KEEP_APP_BIN" => nothing) do
            dest = Pluto.ensure_station_installed()
            @test dest == joinpath(bin, Sys.iswindows() ? "station.cmd" : "station") && isfile(dest)
            @test !isfile(ours_old)                                       # ours, from before: taken away
            @test isfile(someone_elses)                                   # not ours: left
            @test read(joinpath(bin, "spacestation-agent", "brief.md"), String) == Pluto.AGENT_BRIEF
            Sys.iswindows() && @test occursin("station_cli_main", read(dest, String))
            Sys.iswindows() || @test read(dest, String) == Pluto.STATION_SCRIPT
            before = mtime(dest)
            @test Pluto.ensure_station_installed() == dest && mtime(dest) == before   # nothing is written twice
        end
    finally
        popfirst!(DEPOT_PATH)
    end
end

# `station check` outside a workspace's terminal took the first server that answered, and a hub
# answers: it reads no notebook, so the check was refused (issue #168).
@testset "station check: asks a server that can, never a hub" begin
    if !Sys.iswindows()
        asked = Tuple{Int,String}[]
        serve(name) = Pluto.HTTP.serve!("127.0.0.1", 0; listenany=true, verbose=false) do request
            path = Pluto.HTTP.URI(request.target).path
            path == "/api/v1/notebooks" && return Pluto.HTTP.Response(200, "")
            push!(asked, (name, path))
            name == 1 ? Pluto.HTTP.Response(409, "a hub") : Pluto.HTTP.Response(200, ["X-SpaceStation-Check" => "ok"], "fine")
        end
        servers = [serve(1), serve(2), serve(3)]                          # a hub, and the servers of two workspaces
        state, elsewhere, folder = mktempdir(), mktempdir(), mktempdir()
        registry = mkpath(joinpath(state, "pluto", "servers"))
        # (the names decide the order they are looked at in: the hub first, then the other workspace's)
        record(i, hub, workspace) = write(joinpath(registry, "$(i).json"),
            """{"pid": $(getpid()), "host": "127.0.0.1", "port": $(Pluto.HTTP.port(servers[i])), "node": "$(readchomp(`hostname`))", "secret": "s", "workspace": $(workspace), "hub": $(hub), "started_at": 1}\n""")
        record(1, true, "null"); record(2, false, repr(elsewhere)); record(3, false, repr(folder))
        script = joinpath(mktempdir(), "station")
        write(script, Pluto.STATION_SCRIPT)
        notebook = joinpath(folder, "nb.jl")
        write(notebook, "x")
        function check(path)
            empty!(asked)
            said = IOBuffer()
            code = withenv("XDG_STATE_HOME" => state, "SPACESTATION_STATE_HOME" => nothing, "SPACESTATION_PORT" => nothing, "PLUTOSPACE_PORT" => nothing) do
                run(pipeline(ignorestatus(`bash $script check $path`); stdout=devnull, stderr=said)).exitcode
            end
            code, first.(asked), String(take!(said))
        end
        try
            @test check(notebook) == (0, [3], "")                         # the server of the workspace it is in
            outside = joinpath(mktempdir(), "nb.jl")
            write(outside, "x")
            @test check(outside) == (0, [2], "")                          # in nobody's workspace: any that is not a hub
            rm(joinpath(registry, "3.json"))
            @test check(notebook) == (0, [2], "")
            rm(joinpath(registry, "2.json"))
            code, who, said = check(notebook)                             # only a hub: it is not asked, and what to do is said
            @test code == 2 && isempty(who) && occursin("Open the notebook's folder in SpaceStation", said)
            rm(joinpath(registry, "1.json"))
            code, who, said = check(notebook)
            @test code == 2 && occursin("no SpaceStation server on this machine answers", said)
        finally
            foreach(close, servers)
        end
    end
end

# A digest of one line often said nothing: an error's first line can be its name alone (issue #169).
@testset "station status: the first lines of an output, not the first line" begin
    digest = Pluto._api_output_digest
    @test digest("20") == "20"
    @test digest("") == ""
    @test digest("SomeError:\n\n  what went wrong  \n") == "SomeError:\n  what went wrong"
    @test digest(join(1:5, "\n")) == "1\n2\n3\n4\n5"
    @test digest(join(1:6, "\n")) == "1\n2\n3\n4\n5\n… 1 more line"
    @test digest(join(1:9, "\n"), 2) == "1\n2\n… 7 more lines"
    @test digest("é"^3000) == "é"^1000 * "…"                              # one long line is cut too
    @test digest("a"^1500 * "\nb\nc") == "a"^1000 * "…\n… 2 more lines"

    cell = Pluto.Cell("f()\n# more")
    cell.errored = true
    cell.output = Pluto.CellOutput(; body=Dict{Symbol,Any}(:msg => "SomeError:\nwhat went wrong", :stacktrace => Any[]), mime=MIME"application/vnd.pluto.stacktrace+object"())
    nb = Pluto.Notebook([cell])
    line = "[1] $(cell.cell_id) ERRORED\n    code: f()\n    output: SomeError:"
    @test Pluto._api_cell_text_line(nb, 1, cell) == line * "\n            what went wrong"
    @test Pluto._api_cell_text_line(nb, 1, cell; lines=1) == line * "\n            … 1 more line"
    @test startswith(Pluto._api_cell_text_line(nb, 1, cell; note=" (pulled in)"), "[1] $(cell.cell_id) ERRORED (pulled in)\n")
    @test occursin("what went wrong", Pluto._api_notebook_text(nb, Pluto.ServerSession()))
end

# Plots.jl shows itself as SVG, which many who can look at an image cannot look at (issue #170).
@testset "station figure --png: a PNG of what a cell shows as something else" begin
    session = Pluto.ServerSession()
    session.options.evaluation.workspace_use_distributed = false
    svg_and_png = """
    begin
        struct Drawing end
        Base.show(io::IO, ::MIME"image/svg+xml", ::Drawing) = write(io, "<svg/>")
        Base.show(io::IO, ::MIME"image/png", ::Drawing) = write(io, UInt8[0x89, 0x50, 0x4e, 0x47])
        struct Sketch end
        Base.show(io::IO, ::MIME"image/svg+xml", ::Sketch) = write(io, "<svg/>")
        struct Broken end
        Base.show(io::IO, ::MIME"image/svg+xml", ::Broken) = write(io, "<svg/>")
        Base.show(io::IO, ::MIME"image/png", ::Broken) = error("no ink")
    end"""
    nb = Pluto.Notebook(Pluto.Cell.([svg_and_png, "Drawing()", "Sketch()", "Broken()", "1 + 1"]))
    router = Pluto.http_router_for(session)
    function figure(cell; query="")
        r = router(Pluto.HTTP.Request("GET", "/api/v1/notebook/figure?id=$(nb.notebook_id)&cell=$(cell.cell_id)$(query)"))
        r.status, Pluto.HTTP.header(r, "Content-Type"), r.body isa Vector{UInt8} ? r.body : Vector{UInt8}(r.body)
    end
    session.notebooks[nb.notebook_id] = nb
    _, drawing, sketch, broken, number = nb.cells

    # not run yet: said, and no process is started to look at it
    @test figure(drawing; query="&as=png")[1] == 409
    @test Pluto.WorkspaceManager.get_workspace((session, nb); allow_creation=false) === nothing

    Pluto.update_run!(session, nb, nb.cells)
    @test !any(c -> c.errored, nb.cells)
    @test figure(drawing) == (200, "image/svg+xml", codeunits("<svg/>"))   # as before, unless it is asked for
    @test figure(drawing; query="&as=shown")[2] == "image/svg+xml"
    @test figure(drawing; query="&as=png") == (200, "image/png", UInt8[0x89, 0x50, 0x4e, 0x47])
    @test string(drawing.output.mime) == "image/svg+xml"                  # what the cell shows is left alone
    status, _, body = figure(sketch; query="&as=png")
    @test status == 415 && occursin("Sketch", String(copy(body)))
    status, _, body = figure(broken; query="&as=png")
    @test status == 500 && occursin("no ink", String(copy(body)))
    @test figure(number; query="&as=png")[1] == 415 && figure(number)[1] == 415

    # an output kept from an earlier session: its value is not in this process
    drawing.workspace_cold = true
    status, _, body = figure(drawing; query="&as=png")
    @test status == 409 && occursin("station run", String(copy(body)))
    Pluto.WorkspaceManager.unmake_workspace((session, nb); verbose=false)
end

@testset "station: the note in AGENTS.md is three lines, and an old long one becomes it" begin
    block = Pluto._agents_block()
    @test occursin("station guide", block) && count(==('\n'), block) < 12
    old = string("# My project\n\nMine.\n\n", Pluto._AGENTS_BEGIN, "\n\n## Working on Pluto notebooks\n\n", "a long text about pluto-collab\n"^40, "\n", Pluto._AGENTS_END, "\n\nAlso mine.\n")
    new = Pluto._upsert_agents_block(old)
    @test startswith(new, "# My project\n\nMine.\n\n") && endswith(new, "Also mine.\n")
    @test !occursin("pluto-collab", new) && occursin("station guide", new)
    @test Pluto._upsert_agents_block(new) == new
    # a folder that never had it is never written to
    dir = mktempdir()
    session = Pluto.ServerSession(; options=Pluto.Configuration.from_flat_kwargs(; workspace=dir, launch_browser=false))
    withenv("SPACESTATION_AGENTS_MD" => nothing, "PLUTOSPACE_AGENTS_MD" => nothing) do
        Pluto.maybe_write_agents_md(session)
    end
    @test isempty(readdir(dir))
end

@testset "A server passes on the user's environment, and not the session of what started it" begin
    names = ["CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_MESSAGING_TOKEN"]
    withenv((n => "x" for n in names)..., "CLAUDE_CONFIG_DIR" => "/mine", "SPACESTATION_USER_ENV_FILE" => nothing) do
        lock(() -> (Pluto._user_env_cache[] = nothing), Pluto._user_env_lock)
        env = Pluto.user_env()
        @test all(n -> !haskey(env, n), names)                            # terminals and workspace servers start from this
        @test env["CLAUDE_CONFIG_DIR"] == "/mine"                         # what a person set for the program is theirs
        Pluto.forget_foreign_session!()
        @test all(n -> !haskey(ENV, n), names) && ENV["CLAUDE_CONFIG_DIR"] == "/mine"
    end
end

@testset "station check: a notebook's file, read and never run" begin
    # (local: every test file is read into one module, and short names are taken there)
    local A, B, C
    A, B, C = "3e1f0c2a-7d4b-4c1e-9a52-0b6d8f1e2a31", "8a2d5b7c-1f3e-4d6a-b9c8-2e4f6a8b0c1d", "5c03e1c1-1d77-48ce-8a85-e87074385d11"
    dir = mktempdir()
    check(text) = (path = joinpath(dir, "nb-$(rand(UInt32)).jl"); write(path, text); Pluto.check_notebook_file(path))

    ok, report = check(station_notebook_text([A => "x = 1", B => "y = x + 1"]))
    @test ok && occursin("2 cells", report)
    # as Pluto saves it: the two package blocks, and their lines in the order block
    @test check(station_notebook_text([A => "x = 1"]; packages=true))[1]
    @test Pluto.check_notebook_file(joinpath(pkgdir(Pluto), "sample", "Basic.jl"))[1]
    @test Pluto.check_notebook_file(joinpath(pkgdir(Pluto), "sample", "Interactivity.jl"))[1]
    # a notebook made by `station new` (an empty one)
    made = joinpath(dir, "made.jl")
    Pluto.save_notebook(Pluto.emptynotebook(made))
    @test Pluto.check_notebook_file(made)[1]

    # the layout
    ok, report = check(station_notebook_text([A => "x = 1", B => "y = 2"]; order=[A]))
    @test !ok && occursin("`$(B)` has no line in the `# ╔═╡ Cell order:` block", report) && occursin("# ╠═$(B)", report)
    ok, report = check(station_notebook_text([A => "x = 1"]; order=[A, C]))
    @test !ok && occursin("the order block names `$(C)`, and there is no cell with that id", report)
    ok, report = check(station_notebook_text([A => "x = 1", A => "y = 2"]; order=[A]))
    @test !ok && occursin("is used by two cells", report)
    ok, report = check(station_notebook_text(["cell-one" => "x = 1"]))
    @test !ok && occursin("`cell-one` is not a cell id", report)
    ok, report = check(replace(station_notebook_text([A => "x = 1"]), r"# ╔═╡ Cell order:\n.*"s => ""))
    @test !ok && occursin("there is no `# ╔═╡ Cell order:` block", report)
    ok, report = check("x = 1\n")
    @test !ok && occursin("this is not a notebook file", report)
    @test !Pluto.check_notebook_file(joinpath(dir, "not-there.jl"))[1]

    # the code, as Pluto reads it
    ok, report = check(station_notebook_text([A => "x = 1", B => "x = 2"]))
    @test !ok && occursin("Multiple definitions for x", report) && occursin(A, report) && occursin(B, report)
    ok, report = check(station_notebook_text([A => "a = 1\nb = 2"]))
    @test !ok && occursin("more than one expression in one cell", report) && occursin("begin … end", report)
    ok, report = check(station_notebook_text([A => "f(y = "]))
    @test !ok && occursin("does not parse", report) && occursin(A, report)
    ok, report = check(station_notebook_text([A => "p = q + 1", B => "q = p + 1"]))
    @test !ok && occursin("Cyclic references among p and q", report)
    @test check(station_notebook_text([A => "begin\n    a = 1\n    b = 2\nend", B => "md\"text with \$a\""]))[1]
    # several at once: each is said
    ok, report = check(station_notebook_text([A => "x = 1", B => "x = 2", C => "f(y = "]))
    @test !ok && startswith(report, "2 problems:")

    # nothing is run, nothing is written
    marker = joinpath(dir, "ran")
    path = joinpath(dir, "side-effect.jl")
    write(path, station_notebook_text([A => "touch($(repr(marker)))"]))
    before = read(path, String)
    @test Pluto.check_notebook_file(path)[1]
    @test !ispath(marker) && read(path, String) == before && !ispath(path * ".pluto-cache.toml")
end

# Closing a terminal ended its shell with a hangup and then waited for it, in a call that does not
# return to the scheduler. A shell that did not go (one with an agent in front that ignores the
# hangup) held the server's only serving thread for ever: every page of the hub froze, from closing
# one tab, or from asking the server to stop.
@testset "Closing a terminal never waits for a shell that will not go" begin
    if Sys.isunix()
        ticks = Ref(0)
        ticker = @async while true
            ticks[] += 1
            sleep(0.02)
        end
        # ignores the hangup and the polite signals, with a child in front that does too
        pty = Pluto.pty_spawn(["/bin/sh", "-c", "trap '' HUP TERM INT; (trap '' HUP TERM INT; sleep 600) & wait"]; rows=24, cols=80)
        pid = pty.child_pid
        sleep(0.5)
        @test Pluto.pty_alive(pty)
        before = ticks[]
        elapsed = @elapsed Pluto.pty_close!(pty)
        @test elapsed < 5                                              # it came back
        @test ticks[] - before > 20                                    # and other tasks ran all the while
        @test timedwait(() -> ccall(:kill, Cint, (Cint, Cint), pid, Cint(0)) != 0, 5.0) === :ok   # the shell is gone, and collected
        # one that goes when asked is not killed, and costs no wait
        pty = Pluto.pty_spawn(["/bin/sh", "-c", "sleep 600"]; rows=24, cols=80)
        sleep(0.3)
        @test (@elapsed Pluto.pty_close!(pty)) < 1.4
        # one that has gone by itself is collected, and nothing is signalled
        pty = Pluto.pty_spawn(["/bin/sh", "-c", "exit 0"]; rows=24, cols=80)
        sleep(0.5)
        @test (@elapsed Pluto.pty_close!(pty)) < 1.0
        Pluto.pty_close!(pty)                                          # twice is nothing
    end
end
