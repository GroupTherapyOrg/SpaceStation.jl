using Test
import SpaceStation
import HTTP
import Sockets

# `spacestation …` and `SpaceStation.run(…)` are one start. They were two pieces of code: the command
# started a hub, and `run()` a server of one folder that showed the same launcher and could not serve
# what the launcher offered (a workspace on another machine was a link to "Not found!").
@testset "One way to start: the command and SpaceStation.run ask for the same thing" begin
    S = SpaceStation
    dir = mktempdir()
    folder = mkpath(joinpath(dir, "project"))
    notebook = joinpath(dir, "nb.jl")
    write(notebook, "### A Pluto.jl notebook ###\n")
    no_child = Dict{String,String}() # an environment that is not a workspace server's

    # what each of the two would start: (the kind of start, its path, and the options it was given)
    function of_command(args)
        r = S.parse_cli(args)
        @assert r.action == :launch
        plan = S.launch_plan(r.target; cwd=dir)
        (plan.kind, plan.path, r.port, r.on_code_change, r.launch_browser, r.agents_md)
    end
    function of_run(target...; kwargs...)
        r = S.run_request(target...; env=no_child, cwd=dir, kwargs...)
        if r.server
            # one notebook: a server in this process, as the command starts for a notebook
            (:notebook, r.kwargs[:notebook], get(r.kwargs, :port, nothing), get(r.kwargs, :on_code_change, "lazy"), get(r.kwargs, :launch_browser, true), nothing)
        else
            plan = S.launch_plan(r.target; cwd=dir)
            o = r.options
            (plan.kind, plan.path, get(o, :port, nothing), get(o, :on_code_change, "lazy"), get(o, :launch_browser, true), get(o, :agents_md, nothing))
        end
    end

    @testset "the same table, read both ways" begin
        @test of_command(String[]) == of_run() == (:launcher, nothing, nothing, "lazy", true, nothing)
        @test of_command(["project"]) == of_run("project") == (:workspace, folder, nothing, "lazy", true, nothing)
        @test of_command([folder]) == of_run(folder) == of_run(workspace=folder)
        @test of_command(["nb.jl"]) == of_run("nb.jl") == (:notebook, notebook, nothing, "lazy", true, nothing)
        @test of_command(["nb.jl"])[1:2] == of_run(notebook=notebook)[1:2]
        @test of_command(["--port", "4455"]) == of_run(port=4455)
        @test of_command(["--autorun", "project"]) == of_run("project"; on_code_change="autorun")
        @test of_command(["--no-browser"]) == of_run(launch_browser=false)
        @test of_command(["--agents-md", "project"]) == of_run("project"; agents_md=true)
        @test of_command(["--no-agents-md"]) == of_run(agents_md=false)
        @test of_command(["--port", "4455", "--autorun", "--no-browser", "project"]) ==
              of_run("project"; port=4455, on_code_change="autorun", launch_browser=false) ==
              (:workspace, folder, 4455, "autorun", false, nothing)
        @test of_command(["nowhere"])[1] == of_run("nowhere")[1] == :missing
        @test S.launch_plan("~"; cwd=dir) == (kind=:workspace, path=homedir())      # a shell does this for the command
        @test S.launch_plan("~/no-such-$(rand(UInt32))"; cwd=dir).path |> startswith(homedir())   # on every system: `expanduser` does nothing on Windows
        @test S.launch_plan("~project"; cwd=dir).path == joinpath(dir, "~project")   # a name that starts with ~ is a name
    end

    @testset "what the hub process is given says what was asked, whichever way it was asked" begin
        for args in (String[], ["--port", "4455"], ["--autorun", "--no-browser", folder], ["--agents-md"], ["--port", "9", "--no-agents-md", folder])
            r = S.parse_cli(args)
            again = S.parse_cli(S.launch_args(r.target; r.port, r.on_code_change, r.launch_browser, r.agents_md))
            @test again == r
        end
        @test S.launch_args(folder; port=4455, on_code_change="autorun", launch_browser=false) == ["--port", "4455", "--autorun", "--no-browser", folder]
        @test S.launch_args() == String[]
    end

    @testset "the command still refuses what it refused" begin
        @test S.parse_cli(["--help"]).action == :help && S.parse_cli(["-h", "x"]).action == :help
        @test S.parse_cli(["--port"]).code == 1 && S.parse_cli(["--port", "many"]).code == 1
        @test S.parse_cli(["--frobnicate"]).code == 1
        @test S.parse_cli(["collab", "status", "x.jl"]).code == 2
        @test S.main(["--port", "many"]) == 1
        @test S.main(["no-such-file-or-folder-$(rand(UInt32))"]) == 1
        @test_throws ArgumentError S.launch(; on_code_change="sometimes")
    end

    @testset "one server in this process, when that is what is asked for or what the process is" begin
        # an explicit choice: a node's hub is started with `run(launch_browser=false, hub=true)`
        r = S.run_request(; env=no_child, hub=true, launch_browser=false)
        @test r.server && r.kwargs == Dict{Symbol,Any}(:hub => true, :launch_browser => false)
        @test S.run_request(; env=no_child, hub=false, workspace=folder, host="0.0.0.0").server
        # one notebook is one server, with every keyword
        r = S.run_request(; env=no_child, notebook=notebook, workspace_use_distributed=false, require_secret_for_access=false)
        @test r.server && r.kwargs[:workspace_use_distributed] == false
        r = S.run_request("nb.jl"; env=no_child, cwd=dir, port=4455, auto_reload_from_file=true)
        @test r.server && r.kwargs[:notebook] == notebook && r.kwargs[:port] == 4455
        # A workspace server of a hub: a hub from before this change starts its servers with
        # `SpaceStation.run(workspace=…, launch_browser=false)`, and that hub may be running while the
        # package under it is updated. In that process the line must stay a server of that folder.
        child = Dict("SPACESTATION_CHILD_WORKSPACE" => folder)
        r = S.run_request(; env=child, workspace=folder, launch_browser=false)
        @test r.server && r.kwargs == Dict{Symbol,Any}(:workspace => folder, :launch_browser => false)
        # the same line anywhere else is the command's start, for that folder
        r = S.run_request(; env=no_child, workspace=folder, launch_browser=false)
        @test !r.server && r.target == folder && r.options == Dict{Symbol,Any}(:launch_browser => false)
    end

    @testset "a keyword the command has no flag for is refused, and says where it goes" begin
        e = try S.run_request(; env=no_child, host="0.0.0.0", require_secret_for_access=false); nothing catch e; e end
        @test e isa ArgumentError
        @test occursin("run_server", e.msg) && occursin("host, require_secret_for_access", e.msg) && occursin("`port`", e.msg)
        @test_throws ArgumentError S.run_request("project"; env=no_child, cwd=dir, workspace=folder)   # the folder, twice
        @test_throws ArgumentError S.run_request("project"; env=no_child, cwd=dir, hub=true)
        @test_throws ArgumentError S.run_request("project"; env=no_child, cwd=dir, notebook=notebook)
    end

    @testset "run_server is the server that run(; kwargs...) was" begin
        @test hasmethod(S.run_server, Tuple{})
        @test hasmethod(S.run, Tuple{S.ServerSession}) && hasmethod(S.run, Tuple{S.Configuration.Options})
        @test S.Pluto.run_server === S.run_server                                    # under the old name of the module too
    end
end

# The real thing, from a process that has only done `import SpaceStation` (a REPL, a script): the
# launcher it gets is a hub's, as the command's is. Each start is a hub process of its own, in a
# state directory of its own, stopped through its own shutdown route.
@testset "One way to start: SpaceStation.run() from a fresh process is a hub, as the command's is" begin
    free_port() = (s = Sockets.listen(Sockets.localhost, 0); p = Int(Sockets.getsockname(s)[2]); close(s); p)
    folder = mkpath(joinpath(mktempdir(), "opened by run"))
    function started(code::String)
        state = mktempdir()
        port = free_port()
        env = copy(ENV)
        for k in ("SPACESTATION_HUB", "SPACESTATION_CHILD_WORKSPACE", "SPACESTATION_STATE_HOME", "SPACESTATION_DEV_REMOTE_HOSTS", "SPACESTATION_FILE_HELPER", "SPACESTATION_PORT", "SPACESTATION_SECRET")
            delete!(env, k)
        end
        env["XDG_STATE_HOME"] = state
        env["SPACESTATION_KEEP_APP_BIN"] = "1"
        env["SPACESTATION_FILE_HELPER"] = "0"
        env["LAUNCH_PORT"] = string(port)
        env["LAUNCH_FOLDER"] = folder
        log = joinpath(state, "start.log")
        proc = run(pipeline(setenv(`$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) -e $(code)`, env); stdin=devnull, stdout=log, stderr=log); wait=false)
        servers = joinpath(state, "pluto", "servers")
        connection = nothing
        deadline = time() + 240
        while time() < deadline && !process_exited(proc)
            connection = isdir(servers) ? SpaceStation._read_hub_connection(servers) : nothing
            connection === nothing || break
            sleep(0.5)
        end
        (; proc, port, log, connection, servers)
    end
    ask(s, path) = HTTP.get("http://127.0.0.1:$(s.port)$(path)", ["Authorization" => "Bearer $(s.connection.secret)"]; retry=false, redirect=false, status_exception=false, cookies=false, connect_timeout=5, readtimeout=30)
    function stopped(s)
        try # (it may be gone already)
            s.connection === nothing || HTTP.post("http://127.0.0.1:$(s.port)/api/v1/shutdown", ["Authorization" => "Bearer $(s.connection.secret)"]; retry=false, status_exception=false, cookies=false, readtimeout=10)
        catch
        end
        timedwait(() -> process_exited(s.proc), 60.0; pollint=0.25)
        process_exited(s.proc) || kill(s.proc, Base.SIGKILL)
        process_exited(s.proc)
    end

    from_julia = started("import SpaceStation; SpaceStation.run(ENV[\"LAUNCH_FOLDER\"]; launch_browser=false, port=parse(Int, ENV[\"LAUNCH_PORT\"]))")
    from_command = started("import SpaceStation; exit(SpaceStation.main([\"--no-browser\", \"--port\", ENV[\"LAUNCH_PORT\"], ENV[\"LAUNCH_FOLDER\"]]))")
    try
        for s in (from_julia, from_command)
            s.connection === nothing && @info "it did not start; its log:\n" * read(s.log, String)
            @test s.connection !== nothing
            s.connection === nothing && continue
            @test s.connection.port == s.port
            config = String(ask(s, "/api/v1/config").body)
            @test occursin(r"\"hub\":\s*true", config)                                # the launcher is a hub's
            # the folder is a workspace of that hub, at the hub's /w/<id>/ (starting, or already up)
            # (by its name: how a path is spelled, short or long, linked or not, is the hub's to say)
            # (and in a moment: the hub answers from the instant it listens, and opens the folder next)
            listed = ""
            timedwait(60.0; pollint=0.25) do
                listed = String(ask(s, "/api/v1/local/list").body)
                occursin("opened by run", listed)
            end
            @test occursin("opened by run", listed)
            @test occursin(r"\"url\":\s*\"/w/[0-9a-f]{16}/\"", listed) || occursin(r"\"state\":\s*\"starting\"", listed)
            # and an address only a hub has is answered as a hub answers it, not with "Not found!"
            r = ask(s, "/h/nobody/w/$("0"^16)/api/v1/workspace")
            @test r.status == 404 && occursin("host_unknown", String(r.body))
        end
        # The hub lives as long as what started it. What called `run()` is killed here, with no chance
        # to say anything (a closed terminal, a crashed REPL): its hub shuts down by itself, and takes
        # its connection file with it. It used to stay, with its workspace servers, until found by hand.
        if from_julia.connection !== nothing
            kill(from_julia.proc, Base.SIGKILL)
            answers() = try Sockets.close(Sockets.connect(Sockets.localhost, from_julia.port)); true catch; false end
            @test timedwait(() -> !answers(), 60.0; pollint=0.5) == :ok              # on every system: the hub is gone
            # Where a hub outlives what started it (Unix), going is its own ordinary shutdown, and its
            # connection file goes with it. (On Windows a process takes those it started with it, at
            # once, and whether one is running cannot be asked there: `_pid_alive`.)
            Sys.isunix() && @test timedwait(() -> SpaceStation._read_hub_connection(from_julia.servers) === nothing, 60.0; pollint=0.5) == :ok
        end
    finally
        stopped(from_julia)
        @test stopped(from_command)                                                  # asked to stop: the command returns
        @test from_command.proc.exitcode == 0
    end
end

# A Ctrl-C in a terminal is sent to the hub too, and there it lands in whichever task is running.
# What stops the hub is its lifeline: the pipe it is given as stdin by what started it.
@testset "One way to start: the hub is given a lifeline, and only when it is started to be waited for" begin
    unwrap(c) = c isa Cmd ? c : unwrap(c.cmd)
    redirects(c) = c isa Cmd ? Int[] : push!(redirects(c.cmd), c.stream_no)
    pipe = Pipe()
    with = SpaceStation._hub_process_command(["--no-browser"]; lifeline=pipe)
    without = SpaceStation._hub_process_command(["--no-browser"])
    @test any(a -> occursin("main(ARGS; lifeline=true)", a), unwrap(with).exec)
    @test !any(a -> occursin("lifeline", a), unwrap(without).exec)                   # a hub whose stdin is nobody's pipe never reads it
    @test sort(redirects(with)) == sort(redirects(without)) == [0, 1, 2]
    close(pipe)
    # a process that reads its stdin to the end goes when the pipe is closed, and is not signalled for it
    pipe = Pipe()
    proc = run(pipeline(`$(Base.julia_cmd()) --startup-file=no -e "read(stdin); exit(7)"`; stdin=pipe, stdout=devnull, stderr=devnull); wait=false)
    close(pipe.out)
    sleep(1.0)
    @test !process_exited(proc)
    SpaceStation._stop_hub_process(proc, pipe; grace=30.0)
    @test process_exited(proc) && proc.exitcode == 7
    # and one that does not go is ended all the same, after the grace it was given
    pipe = Pipe()
    proc = run(pipeline(`$(Base.julia_cmd()) --startup-file=no -e "sleep(600)"`; stdin=pipe, stdout=devnull, stderr=devnull); wait=false)
    close(pipe.out)
    t = @elapsed SpaceStation._stop_hub_process(proc, pipe; grace=2.0)
    @test process_exited(proc) && t < 20
end
