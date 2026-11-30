# cli.jl — the `spacestation` command (a proper Julia app via Pkg.Apps).
#
# Install:  julia> import Pkg; Pkg.Apps.add(url="https://github.com/GroupTherapyOrg/SpaceStation.jl")
# Or:       julia> import SpaceStation; SpaceStation.run()   # the same start, from a REPL
# Then:     $ spacestation                     # workspace opener (pick a folder)
#           $ spacestation .                   # current folder as workspace
#           $ spacestation ~/project           # that folder as workspace
#           $ spacestation notebook.jl         # open one notebook
#           $ spacestation --autorun …         # classic Pluto reactivity instead of lazy
#           $ spacestation --port 1234 …
#           $ spacestation --no-browser …

"""
The command that runs the hub for `spacestation …`: this same Julia, marked as a hub before it imports
anything.

`addenv`, not `setenv`: the hub is where terminals, SSH tunnels and workspace servers come from, so it
needs the environment the command was run in (PATH, HOME, SSH_AUTH_SOCK, LANG, JULIA_*, XDG_*) plus
the one marker. With `setenv` it got the marker and nothing else. And its output is this command's
output: `run` without `wait` sends a process's streams to devnull unless told otherwise, which hid
the address that `--no-browser` exists to print.
"""
function _hub_process_command(args; lifeline=nothing)
    code = lifeline === nothing ? "import SpaceStation; exit(SpaceStation.main(ARGS))" : "import SpaceStation; exit(SpaceStation.main(ARGS; lifeline=true))"
    cmd = `$(Base.julia_cmd()) --startup-file=no $(SERVER_THREAD_FLAGS) --project=$(something(Base.active_project(), pkgdir(@__MODULE__))) -e $(code) -- $(args)`
    pipeline(addenv(cmd, "SPACESTATION_HUB" => "1"); stdin=something(lifeline, stdin), stdout, stderr)
end

"""
Stop the hub this process started and waits for: close its lifeline, which it takes as the request
to shut down (its workspace servers, its tunnels, its files), and wait for it to have done so.

Never a signal behind the close. A Ctrl-C in a terminal is sent to the hub too, and there it is
thrown into whichever of its tasks happens to be running: often not the one that would shut it
down, so the hub stayed up, was sent SIGTERM a while later and died at once, with its workspace
servers left running and its connection files left behind. The lifeline does not depend on where
an exception lands. One that still has not gone after `grace` is killed outright: SIGKILL is not
handled by the process, so it cannot be half handled (FileHelper.jl has the story of a SIGTERM
behind a close).
"""
function _stop_hub_process(proc, lifeline; grace::Real=30.0)
    try close(lifeline.in) catch end
    timedwait(() -> process_exited(proc), Float64(grace); pollint=0.1)
    process_exited(proc) || (try kill(proc, Base.SIGKILL) catch end)
    wait(proc)
    nothing
end

###
# One way to start.
#
# `spacestation …` (the app) and `SpaceStation.run(…)` (the package, from a REPL: the only way on a
# Julia without apps) are the same start. Both end in `launch`, the command through `parse_cli` and
# the package through `run_request`, so what one of them starts the other starts too: a hub for the
# launcher or a folder, one server for one notebook. They were two pieces of code, and `run()` started
# a server of one folder that showed the launcher and could not serve what the launcher offered
# (a workspace on another machine was a link to "Not found!").
###

const HELP = """
SpaceStation 🟢🟣🔴 — a workspace for Pluto.jl notebooks, for humans and agents together.

Usage:
  spacestation                    open the workspace picker in your browser
  spacestation <folder>           open a folder as the workspace
  spacestation <notebook.jl>      open a single notebook
  spacestation --port <n>         pick a port
  spacestation --autorun          classic Pluto reactivity (default is lazy/collab mode)
  spacestation --no-browser       don't open the browser
  spacestation --agents-md        write a short note into the workspace's AGENTS.md and
                               CLAUDE.md that points an agent at `station guide` (for agents
                               that are not started in a workspace's terminal). Never
                               written unasked; where it is, it is kept current, and
                               --no-agents-md stops that. Kept out of git status.

From Julia it is the same thing: SpaceStation.run(), SpaceStation.run("folder"),
SpaceStation.run("notebook.jl"), with port=, on_code_change="autorun", launch_browser=false.

In lazy mode (the default), a change to a notebook's file, yours or an agent's, marks cells
stale instead of running them; outputs are cached in <notebook>.jl.pluto-cache.toml and
survive restarts.

Agents: every terminal of a workspace has `station`, the command an agent works with the
live notebooks through. `station claude`, `station codex` and `station agy` start that
agent already knowing where it is; any other agent only needs to be told to run
`station guide`. Nothing has to be set up, and nothing is written into your project.
"""

"What a start can be told, by a flag of the command or by a keyword of `run`."
const LAUNCH_KEYWORDS = (:port, :launch_browser, :on_code_change, :agents_md)

"""
What a command line asks for: `(action, message, target, port, on_code_change, launch_browser, agents_md)`.
`action` is `:launch`, `:help`, or `:refused` (with `message` and the exit `code`).
"""
function parse_cli(args)
    args = filter(a -> a != "--", collect(String, args))
    request(; action=:launch, message="", code=0, target=nothing, port=nothing, on_code_change="lazy", launch_browser=true, agents_md=nothing) =
        (; action, message, code, target, port, on_code_change, launch_browser, agents_md)

    # `spacestation collab …` was the agents' command before there was `station`, which is on PATH
    # beside this one and does all of it. Said, and not run: two names for one thing is how an
    # agent's instructions go stale.
    if !isempty(args) && args[1] == "collab"
        return request(; action=:refused, code=2, message="`spacestation collab` is now `station`:  station $(join(args[2:end], " "))")
    end
    ("--help" in args || "-h" in args) && return request(; action=:help)

    port = nothing
    on_code_change = "lazy"
    launch_browser = true
    agents_md = nothing
    target = nothing
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--port"
            i += 1
            i <= length(args) || return request(; action=:refused, code=1, message="--port needs a number")
            port = tryparse(Int, args[i])
            port === nothing && return request(; action=:refused, code=1, message="--port needs a number")
        elseif a == "--autorun"
            on_code_change = "autorun"
        elseif a == "--no-browser"
            launch_browser = false
        elseif a == "--agents-md"
            agents_md = true
        elseif a == "--no-agents-md"
            agents_md = false
        elseif startswith(a, "-")
            return request(; action=:refused, code=1, message="unknown option: $a (see --help)")
        else
            target = a
        end
        i += 1
    end
    request(; target, port, on_code_change, launch_browser, agents_md)
end

"The command line that asks for this start: what the hub process is given, and what would be typed after `spacestation`."
function launch_args(target::Union{Nothing,AbstractString}=nothing; port::Union{Nothing,Integer}=nothing, on_code_change::AbstractString="lazy", launch_browser::Bool=true, agents_md::Union{Nothing,Bool}=nothing)::Vector{String}
    args = String[]
    port === nothing || append!(args, ["--port", string(port)])
    on_code_change == "autorun" && push!(args, "--autorun")
    launch_browser || push!(args, "--no-browser")
    agents_md === nothing || push!(args, agents_md ? "--agents-md" : "--no-agents-md")
    target === nothing || push!(args, String(target))
    args
end

"""
What `target` is: nothing (`:launcher`), a folder (`:workspace`), a file (`:notebook`), or not there
(`:missing`). A relative path is one from `cwd`, and `~` is the home folder (a shell has done that
for the command; nothing has for `run("~/project")`).
"""
function launch_plan(target::Union{Nothing,AbstractString}=nothing; cwd::AbstractString=pwd())
    target === nothing && return (kind=:launcher, path=nothing)
    # (by hand: `expanduser` leaves `~` as it is on Windows)
    t = String(target)
    t = t == "~" ? homedir() : (startswith(t, "~/") || startswith(t, "~\\")) ? joinpath(homedir(), t[3:end]) : t
    resolved = isabspath(t) ? t : normpath(joinpath(cwd, t))
    (kind=isdir(resolved) ? :workspace : isfile(resolved) ? :notebook : :missing, path=resolved)
end

"""
    launch(target=nothing; port, on_code_change, launch_browser, agents_md, cwd) -> exit code

Start SpaceStation: the launcher (no target), a folder as a workspace, or one notebook. Returns when
it has stopped. This is everything `spacestation …` does after reading its arguments, and everything
`SpaceStation.run(…)` does.
"""
function launch(target::Union{Nothing,AbstractString}=nothing; port::Union{Nothing,Integer}=nothing, on_code_change::AbstractString="lazy", launch_browser::Bool=true, agents_md::Union{Nothing,Bool}=nothing, cwd::AbstractString=pwd(), lifeline::Bool=false)::Int
    on_code_change in ("lazy", "autorun") || throw(ArgumentError("on_code_change is \"lazy\" or \"autorun\", not $(repr(on_code_change))"))
    agents_md === nothing || (ENV["SPACESTATION_AGENTS_MD"] = agents_md ? "1" : "0")
    plan = launch_plan(target; cwd)
    if plan.kind == :missing
        println("no such file or folder: $(plan.path)")
        return 1
    end
    if plan.kind == :notebook
        # a single notebook: a plain server, as always
        run_server(; on_code_change, launch_browser, (port === nothing ? () : (port=port,))..., notebook=plan.path)
        return 0
    end
    # The launcher, and a folder: a workspace HUB (src/webserver/Proxy.jl). It never runs a notebook
    # itself; each folder gets a child server it relays to, at /w/<id>/.
    #
    # A hub is marked in its environment BEFORE `import SpaceStation` (SPACESTATION_HUB=1 skips the
    # registry parse at import) and serves with `--threads=4,1`; this process is neither (the app's
    # own process is not, and a REPL that has the package loaded cannot become one), so it starts one
    # that is and waits for it, forwarding its exit code.
    #
    # The hub lives as long as this process wants it: it is given a pipe as its stdin, and stops
    # when the pipe closes. That is this process stopping it (Ctrl-C here), and it is also this
    # process being gone, however it went (killed, its terminal closed), so a hub is never left
    # behind by what started it.
    if !PkgCompat.is_hub_process()
        pipe = Pipe()
        proc = Base.run(_hub_process_command(launch_args(plan.path; port, on_code_change, launch_browser, agents_md); lifeline=pipe); wait=false)
        close(pipe.out)
        try
            wait(proc)
        catch e
            e isa InterruptException || rethrow()
            _stop_hub_process(proc, pipe)
        finally
            try close(pipe.in) catch end
        end
        return proc.exitcode
    end
    workspace = plan.kind == :workspace ? plan.path : nothing
    session = ServerSession(; options=Configuration.from_flat_kwargs(; on_code_change, launch_browser=false, hub=true, (port === nothing ? () : (port=port,))...))
    server = run!(session)
    # until what started this hub closes the pipe, or is gone: then the ordinary shutdown
    stopping = Ref(false)
    lifeline && @async begin
        try read(stdin) catch end
        stopping[] = true
        request_server_shutdown()
    end
    launcher_url = "http://localhost:$(session.options.server.port)/?secret=$(session.secret)"
    try
        if workspace !== nothing
            s = open_local_session!(workspace)
            deadline = time() + 240
            while s.state ∉ ("ready", "error") && time() < deadline
                sleep(0.5)
            end
            if s.state == "ready"
                url = "http://localhost:$(session.options.server.port)$(_local_session_url(s))?secret=$(session.secret)"
                @info "\nWorkspace $(workspace) is at $(url)\n"
                launch_browser && open_in_default_browser(url; wait=false)
            elseif !stopping[] # (stopped while it was starting is not a failure to start)
                @warn "the workspace server for $(workspace) did not start: $(s.detail) — opening the launcher instead"
                launch_browser && open_in_default_browser(launcher_url; wait=false)
            end
        elseif launch_browser
            open_in_default_browser(launcher_url; wait=false)
        end
        Base.wait(server)
    catch e
        # Ctrl-C while the first workspace is still starting: stop the hub the ordinary way, which
        # reaps the child it just spawned (on_shutdown → close_all_local_sessions)
        e isa InterruptException || rethrow()
        close(server)
    end
    return 0
end

"""
What a call of `run` asks for: `(server=true, kwargs)` for one server in this process
([`run_server`](@ref)), or `(server=false, target, options)` for the start the command makes
([`launch`](@ref)).

One server, when the call says so or the process is one that must be:
- `hub=` is given (an explicit choice: the hub a node is started with passes `hub=true`),
- `notebook=` is given, or the target is a file (the command opens one notebook the same way),
- this process is a workspace server of a hub (`SPACESTATION_CHILD_WORKSPACE`). A hub that was
  started before an update starts its workspace servers with the code it has in memory,
  `SpaceStation.run(workspace=…)`, and that has to stay a server of that folder.

Everything else is the command's start, and takes what the command takes.
"""
function run_request(target::Union{Nothing,AbstractString}=nothing; env=ENV, cwd::AbstractString=pwd(), kwargs...)
    kw = Dict{Symbol,Any}(kwargs)
    one_server(why) = (target === nothing || throw(ArgumentError("SpaceStation.run($(repr(target)); …): a path cannot be given together with $(why)")); (server=true, kwargs=kw))
    haskey(kw, :hub) && return one_server("`hub=`")
    haskey(env, "SPACESTATION_CHILD_WORKSPACE") && return (server=true, kwargs=(target === nothing ? kw : merge(kw, Dict{Symbol,Any}(:workspace => target))))
    haskey(kw, :notebook) && return one_server("`notebook=`")
    if haskey(kw, :workspace)
        target === nothing || throw(ArgumentError("SpaceStation.run: give the folder once, as the first argument or as `workspace=`"))
        target = pop!(kw, :workspace)
    end
    if target !== nothing && launch_plan(target; cwd).kind == :notebook
        agents_md = pop!(kw, :agents_md, nothing)
        agents_md === nothing || (env["SPACESTATION_AGENTS_MD"] = agents_md ? "1" : "0")
        return (server=true, kwargs=merge(kw, Dict{Symbol,Any}(:notebook => launch_plan(target; cwd).path)))
    end
    extra = sort!(collect(setdiff(keys(kw), LAUNCH_KEYWORDS)))
    isempty(extra) || throw(ArgumentError(
        "SpaceStation.run starts SpaceStation the way the `spacestation` command does, and takes what the command takes: " *
        join(("`$(k)`" for k in LAUNCH_KEYWORDS), ", ") * ". For one server in this process with every Pluto keyword (" *
        join(extra, ", ") * "), call SpaceStation.run_server(…)."))
    (server=false, target=target === nothing ? nothing : String(target), options=kw)
end

function main(args; lifeline::Bool=false)
    request = parse_cli(args)
    if request.action == :help
        println(HELP)
        return 0
    elseif request.action == :refused
        println(request.code == 2 ? stderr : stdout, request.message)
        return request.code
    end
    # `pwd()` now: Pkg.Apps shims may change cwd before invoking julia
    launch(request.target; request.port, request.on_code_change, request.launch_browser, request.agents_md, cwd=pwd(), lifeline)
end

# Mark `main` as the entry point (`julia -m SpaceStation`, Pkg.Apps). `Base.@main` only exists on
# Julia ≥ 1.11 — on 1.10 there is no app entry point, but the package must still precompile.
@static if isdefined(Base, Symbol("@main"))
    @eval (@main)
end
