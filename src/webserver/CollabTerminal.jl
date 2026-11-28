###
# The SpaceStation integrated terminal: a WebSocket ⇄ PTY bridge with PERSISTENT sessions.
#
# A client connects a websocket to `/terminal?tid=<id>` (authenticated with the normal
# Pluto secret — cookie or ?secret=…). The shell session belongs to the `tid`, not the
# socket: disconnecting (page refresh, network blip) leaves the shell running; the next
# connection with the same tid replays recent scrollback and reattaches — tmux semantics
# without tmux. Several sockets may attach to one tid (mirrored terminals).
#
# Wire protocol (deliberately trivial, no parser needed on either side):
#   client → server (text frames):   "0:<raw input>"      keystrokes for the shell
#                                    "1:<rows>,<cols>"     terminal was resized
#                                    "2:<ext>:<base64>"    a pasted image (see _handle_paste)
#   server → client (binary frames): raw PTY output bytes  (feed straight to xterm.js)
#
# Shells end when they exit (or the server stops). The scrollback ring holds the last
# $(TERMINAL_SCROLLBACK_LIMIT) bytes for replay on reattach.
###

import Base64

const TERMINAL_SCROLLBACK_LIMIT = 200_000

# Pasted images are written to a per-terminal temp dir (never the workspace) so a CLI agent running in
# the shell — local or, over SSH, on the remote — can open them. Bounded so storage can't grow without
# limit: a hard size cap per paste plus a small ring of the most-recent files, and the whole dir is
# removed when the shell exits.
const TERMINAL_PASTE_MAX_BYTES = 10 * 1024 * 1024
const TERMINAL_PASTE_KEEP = 10

mutable struct CollabTerminal
    pty::PTY
    scrollback::Vector{UInt8}
    scrollback_trimmed::Bool   # the ring has rolled over — its start may be mid-escape-sequence
    clients::Set{Any}
    lock::ReentrantLock
    pump::Task
    cwd::String   # the folder this shell was started in — so we can tell when the workspace changed under it
    paste_dir::String   # per-terminal temp dir for pasted images (created lazily, removed when the shell exits)
    root::String   # the workspace it was opened from ("" when the page did not say) — whose list it is in
    started::Float64   # when, so that a list of them is in the order they were opened
end

const COLLAB_TERMINALS = Dict{String,CollabTerminal}()
const COLLAB_TERMINALS_LOCK = ReentrantLock()

# A question to the page a terminal is shown in (`station context`: what is the person looking at?),
# asked and answered over the terminal's own connection. The page is the only one that knows; the
# first page to answer is the answer. id of the question => where its answer is put.
const TERMINAL_QUESTIONS = Dict{String,Channel{String}}()
const TERMINAL_QUESTIONS_LOCK = ReentrantLock()

"Send a text frame (the attach protocol's kind: never shell output) to every page that shows this terminal. How many got it."
function tell_terminal_pages(t::CollabTerminal, frame::String)::Int
    lock(t.lock) do
        n = 0
        for client in collect(t.clients)
            try
                HTTP.WebSockets.send(client, frame)
                n += 1
            catch
            end
        end
        n
    end
end

"""
Ask the pages that show this terminal something, and wait a moment for the first answer: the text a
page gave, or `nothing` when no page has it open or none answered in time.
"""
function ask_terminal_pages(t::CollabTerminal, what::String; format::String="text", timeout::Real=3.0)::Union{Nothing,String}
    rid = bytes2hex(rand(UInt8, 8))
    answer = Channel{String}(1)
    lock(() -> (TERMINAL_QUESTIONS[rid] = answer), TERMINAL_QUESTIONS_LOCK)
    try
        tell_terminal_pages(t, """{"ui":{"ask":$(_json_string(what)),"rid":"$(rid)","format":$(_json_string(format))}}""") == 0 && return nothing
        timedwait(() -> isready(answer), Float64(timeout); pollint=0.02) === :ok ? take!(answer) : nothing
    finally
        lock(() -> delete!(TERMINAL_QUESTIONS, rid), TERMINAL_QUESTIONS_LOCK)
    end
end

"Shell-quote a path for `sh -c`."
_shquote(s::String) = "'" * replace(s, "'" => "'\\''") * "'"

"Filesystem-safe form of a terminal id, for naming its paste temp dir."
function _safe_tid(tid::AbstractString)
    s = filter(c -> isletter(c) || isdigit(c) || c in ('-', '_'), String(tid))
    isempty(s) ? "default" : s
end

"Keep only the `keep` most-recently-modified files in `dir`, deleting the rest. The paste ring."
function _prune_paste_dir(dir::String, keep::Int)
    isdir(dir) || return
    files = filter(isfile, [joinpath(dir, f) for f in readdir(dir)])
    length(files) <= keep && return
    sort!(files; by=mtime)
    for f in files[1:(length(files)-keep)]
        try
            rm(f; force=true)
        catch
        end
    end
end

"""
Handle a pasted image. `payload` is `<ext>:<base64>`: decode it, write it to the terminal's temp dir
(bounded by [`TERMINAL_PASTE_MAX_BYTES`] and a [`TERMINAL_PASTE_KEEP`]-file ring — never the workspace),
and type the file's path into the shell so a CLI agent can open it. The path lands on whichever machine
the shell runs on, so this works identically for a local shell and an SSH-remote one. Malformed or
oversized pastes are silently dropped.
"""
function _handle_paste(t::CollabTerminal, payload::AbstractString)
    p = String(payload)
    sep = findfirst(==(':'), p)
    sep === nothing && return
    ext = lowercase(filter(c -> isletter(c) || isdigit(c), p[1:sep-1]))
    isempty(ext) && (ext = "png")
    bytes = try
        Base64.base64decode(p[sep+1:end])
    catch
        return
    end
    (isempty(bytes) || length(bytes) > TERMINAL_PASTE_MAX_BYTES) && return
    try
        mkpath(t.paste_dir)
        _prune_paste_dir(t.paste_dir, TERMINAL_PASTE_KEEP - 1)
        path = joinpath(t.paste_dir, "paste-$(time_ns()).$(ext)")
        write(path, bytes)
        # type the path (with a trailing space, never a newline — don't submit for the user)
        pty_write(t.pty, path * " ")
    catch
    end
end

"""
Resolve the directory an integrated terminal should open in. Preference order:

 1. a directory the client explicitly asked for — the workspace root it is *currently showing*.
    This is what makes the terminal follow the open workspace, whether that's a local folder or an
    ssh-remote one (the remote's own Land page reports the remote root), and it is robust against the
    shell having been spawned before the workspace was set;
 2. the server's current `workspace_folder`;
 3. the user's home directory, as a last resort.

Anything that isn't an existing directory is skipped.
"""
function _resolve_terminal_cwd(session::ServerSession, requested::Union{Nothing,AbstractString})::String
    for cand in (requested, session.options.server.workspace_folder)
        cand === nothing && continue
        s = String(cand)
        isempty(s) && continue
        p = tamepath(s)
        # a hub asks a file helper (one stat, with a deadline); no answer is not a no: the shell will see for itself
        hub_isdir(p) === false || return p
    end
    user_home()
end

"Pick the interactive shell exe for a Windows terminal, VS Code-style: PowerShell 7, then
Windows PowerShell, then cmd. Overridable with SPACESTATION_SHELL (name on PATH or full path)."
function _windows_shell_exe()::String
    override = get(ENV, "SPACESTATION_SHELL", get(ENV, "PLUTOSPACE_SHELL", ""))
    if !isempty(override)
        return isfile(override) ? override : something(Sys.which(override), override)
    end
    for exe in ("pwsh", "powershell", "cmd")
        p = Sys.which(exe)
        p === nothing || return p
    end
    "cmd.exe"
end

"""
The server a terminal's agent surface should point at: the workspace's own child server when this
process is a hub relaying that folder (Proxy.jl) — that is where its notebooks are — else this
server. `station` in that terminal then targets the right process without discovery.
"""
function _terminal_target(session::ServerSession, dir::String)
    s = lock(() -> get(LOCAL_SESSIONS, tamepath(dir), nothing), LOCAL_SESSIONS_LOCK)
    if s !== nothing && s.state == "ready" && s.port > 0
        return (s.port, s.secret)
    end
    (session.options.server.port, session.secret)
end

# The `julia --project=<env>` line for a notebook that is open in this workspace's child server
# (`/api/v1/notebook/env` there), or nothing when this process has no child for the folder, the
# child does not know the notebook, or it has no environment to name (see `notebook_env_command`).
function _child_notebook_env_command(session::ServerSession, cwd::AbstractString, notebook_id::AbstractString)::Union{Nothing,String}
    isempty(cwd) && return nothing
    port, secret = _terminal_target(session, String(cwd))
    port == session.options.server.port && return nothing # no child: this server is the notebook's home, and it did not know the id
    try
        r = HTTP.get("http://127.0.0.1:$(port)/api/v1/notebook/env?id=$(HTTP.escapeuri(notebook_id))&secret=$(HTTP.escapeuri(secret))"; connect_timeout=3, readtimeout=10, retry=false, status_exception=false)
        r.status == 200 || return nothing
        body = String(r.body)
        m = match(r"\"command\":\"((?:[^\"\\\\]|\\\\.)*)\"", body)
        m === nothing ? nothing : _json_unescape(String(m.captures[1]))
    catch e
        @debug "could not ask the workspace server for the notebook's environment" exception = e
        nothing
    end
end

function _spawn_workspace_shell(session::ServerSession, dir::String; rows::Int=24, cols::Int=80, tid::String="")
    # Make this terminal "just work" for any CLI coding agent: the live server's port + secret
    # so tools target the right session without discovery, and the apps bin (where `station`
    # was installed) prepended to PATH defensively.
    port, secret = _terminal_target(session, dir)
    # `station` and what it tells an agent (AgentSurface.jl). Its directory goes on PATH; the name is
    # not one anything else has, so it is found wherever a login shell's profile leaves the directory.
    tools = ensure_agent_tools()
    # (on Windows it is `station.cmd`, beside `spacestation`: AgentSurface.jl)
    banner = string(
        "\e[1m🟢🟣🔴 SpaceStation\e[0m — the notebooks of this folder are live in your browser.\r\n",
        "An agent that knows its way here:  \e[36mstation claude\e[0m  ·  \e[36mstation codex\e[0m  ·  \e[36mstation agy\e[0m\r\n",
        "Any other agent: tell it to run  \e[36mstation guide\e[0m\r\n\r\n",
    )
    # The process that owns this terminal and the page around it (a hub, or this server itself), and
    # which terminal this is: how `station open` reaches the browser tab the person is looking at.
    surface = Dict{String,String}(
        "SPACESTATION_HUB_PORT" => string(something(session.options.server.port, "")),
        "SPACESTATION_HUB_SECRET" => session.secret,
        "SPACESTATION_TERMINAL" => tid,
    )

    @static if Sys.iswindows()
        # The agent surface as real environment variables (ConPTY sets them via the process
        # environment block — no shell-syntax differences), and ConPTY sets the working dir
        # directly (lpCurrentDirectory), so no `cd` is needed.
        env = Dict{String,String}(
            "SPACESTATION" => "1",
            "SPACESTATION_PORT" => (port === nothing ? "" : string(port)),
            "SPACESTATION_SECRET" => secret,
            "SPACESTATION_WORKSPACE" => dir,
            # Pre-release aliases retained so existing agent scripts keep working.
            "PLUTOSPACE" => "1",
            "PLUTOSPACE_PORT" => (port === nothing ? "" : string(port)),
            "PLUTOSPACE_SECRET" => secret,
            "PLUTOSPACE_WORKSPACE" => dir,
            "PATH" => string(apps_bin_dir(), ";", get(ENV, "PATH", "")),
        )
        merge!(env, surface)
        shell = _windows_shell_exe()
        if endswith(lowercase(shell), "cmd.exe")
            # cmd: no ANSI banner, just open in the workspace — in UTF-8 (chcp 65001) so tools
            # that write raw UTF-8 render correctly.
            pty_spawn([shell, "/K", "chcp 65001 >nul"]; dir=dir, env=env, rows=rows, cols=cols)
        else
            # PowerShell: print the banner, then stay interactive (-NoExit). The banner is
            # base64-encoded so its ANSI/emoji survive command-line quoting intact. The console
            # must be switched to UTF-8 FIRST: Windows PowerShell 5.1 encodes [Console]::Write
            # through the legacy OEM codepage, which turns the banner's emoji into "??????" and
            # the em-dash into "-" — and any child that writes raw UTF-8 would mojibake the same
            # way. (BOM-less UTF8Encoding, or 5.1 prepends a stray ï»¿; InputEncoding in a try
            # because some hosts reject the setter.)
            b64 = Base64.base64encode(banner)
            setup = string(
                "\$e=[Text.UTF8Encoding]::new(\$false); ",
                "try{[Console]::OutputEncoding=\$e; [Console]::InputEncoding=\$e}catch{}; \$OutputEncoding=\$e; ",
                "\$b=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$(b64)')); [Console]::Write(\$b)",
            )
            pty_spawn([shell, "-NoLogo", "-NoExit", "-Command", setup]; dir=dir, env=env, rows=rows, cols=cols)
        end
    else
        shell = get(ENV, "SHELL", Sys.isapple() ? "/bin/zsh" : "/bin/bash")
        # The agent surface goes into the shell's ENVIRONMENT, as on Windows above, and never onto a
        # command line: it used to be `sh -c "… export SPACESTATION_SECRET='…'; …"`, and a command
        # line can be read by every other user of the machine (`ps`) for as long as it runs. On a
        # shared compute node that is the secret of the workspace's server, shown to the node.
        env = Dict{String,String}(
            "SPACESTATION" => "1",
            "SPACESTATION_PORT" => (port === nothing ? "" : string(port)),
            "SPACESTATION_SECRET" => secret,
            "SPACESTATION_WORKSPACE" => dir,
            # Pre-release aliases retained so existing agent scripts keep working.
            "PLUTOSPACE" => "1",
            "PLUTOSPACE_PORT" => (port === nothing ? "" : string(port)),
            "PLUTOSPACE_SECRET" => secret,
            "PLUTOSPACE_WORKSPACE" => dir,
            "PATH" => string((tools === nothing ? "" : tools * ":"), apps_bin_dir(), ":", get(user_env(), "PATH", get(ENV, "PATH", ""))),
        )
        merge!(env, surface)
        # a login shell, already cd'ed into the workspace, with a banner
        cmd = "cd $(_shquote(dir)) && printf %s $(_shquote(banner)); exec $(_shquote(shell)) -l"
        pty_spawn(["/bin/sh", "-c", cmd]; rows=rows, cols=cols, env=env)
    end
end

"""
Where a notebook's packages come from: the environment Pluto manages for it, else the project its own
code activated (asked of its process, which has to be running). `nothing` when neither is known.
"""
function notebook_env_dir(notebook::Notebook; session::Union{Nothing,ServerSession}=nothing)::Union{Nothing,String}
    ctx = notebook.nbpkg_ctx
    if ctx !== nothing
        env_dir = try
            PkgCompat.env_dir(ctx)
        catch
            nothing
        end
        return (env_dir === nothing || isempty(env_dir)) ? nothing : String(env_dir)
    end
    session === nothing && return nothing
    workspace = try
        WorkspaceManager.get_workspace((session, notebook); allow_creation=false)
    catch
        nothing
    end
    workspace isa WorkspaceManager.Workspace || return nothing
    answer = Channel{Any}(1)
    @async put!(answer, try
        WorkspaceManager.Malt.remote_eval_fetch(workspace.worker, :(Base.active_project()))
    catch
        nothing
    end)
    timedwait(() -> isready(answer), 3.0; pollint=0.02) == :ok || return nothing
    project = take!(answer)
    (project isa AbstractString && !isempty(project)) ? String(dirname(project)) : nothing
end

"""
The shell command that activates a notebook's package environment, exactly as a user would type it
(issue #29): `julia --project=<env>` with THIS server's Julia — the notebook process runs on the same
binary, so the Manifest in that environment is only valid for it. `julia` is spelled bare when that
is what `julia` on PATH resolves to, and as a full path otherwise, so the line always works when
retyped. Quoted for the shell the terminal actually runs (POSIX sh, PowerShell, or cmd).

A notebook that activates a project itself (`Pkg.activate(...)` in a cell, the usual thing for the
notebooks of a repository) has no Pluto-managed environment; its environment is that project, and
its running process is asked which one it is. The menu item used to be greyed out for every such
notebook, with no word why.

Returns `nothing` when there is nothing to open: the notebook has not run yet, or its process does
not answer in a moment (a cell that computes without a pause holds it).
"""
function notebook_env_command(notebook::Notebook; session::Union{Nothing,ServerSession}=nothing)::Union{Nothing,String}
    env_dir = notebook_env_dir(notebook; session)
    env_dir === nothing && return nothing
    julia_path = joinpath(Sys.BINDIR, Base.julia_exename())
    on_path = Sys.which("julia")
    same = on_path !== nothing && try
        realpath(on_path) == realpath(julia_path)
    catch
        false
    end
    julia = same ? "julia" : julia_path
    if Sys.iswindows()
        shell = _windows_shell_exe()
        if endswith(lowercase(shell), "cmd.exe")
            "\"$(julia)\" --project=\"$(env_dir)\""
        else
            # PowerShell: a path with spaces or a full path needs the call operator
            exe = same ? "julia" : "& '$(replace(julia, "'" => "''"))'"
            "$(exe) --project='$(replace(env_dir, "'" => "''"))'"
        end
    else
        "$(same ? "julia" : _shquote(julia)) --project=$(_shquote(env_dir))"
    end
end

"Get the live terminal for this id, or (re)create one. The pump task forwards PTY output to every attached socket and maintains the scrollback ring."
function _get_or_create_terminal(session::ServerSession, tid::String; requested_cwd::Union{Nothing,AbstractString}=nothing, rows::Int=24, cols::Int=80, run::Union{Nothing,String}=nothing, root::AbstractString="")::CollabTerminal
    lock(COLLAB_TERMINALS_LOCK) do
        target = _resolve_terminal_cwd(session, requested_cwd)
        existing = get(COLLAB_TERMINALS, tid, nothing)
        if existing !== nothing && pty_alive(existing.pty)
            # Reattach to the persistent shell, wherever the client says it is now. A terminal's id is
            # its own (a page makes a random one per terminal, per workspace), so the same id is the
            # same terminal. It used to be ended when the client named another folder than the one
            # it was started in: a terminal opened on a subfolder, reattached after a reload by a
            # page that had only remembered the workspace's root, lost its shell and its job.
            return existing
        end

        # Per-instance temp dir (the time_ns suffix keeps it unique): switching workspace retires this
        # shell and starts a new one with the same tid, and we must not let the retired shell's teardown
        # delete the new shell's pasted files.
        paste_dir = joinpath(tempdir(), "spacestation-paste-$(_safe_tid(tid))-$(time_ns())")
        t = CollabTerminal(_spawn_workspace_shell(session, target; rows=rows, cols=cols, tid=tid), UInt8[], false, Set{Any}(), ReentrantLock(), @async(nothing), target, paste_dir, _terminal_root(root), time())
        # A command to run in the NEW shell, typed ahead as keystrokes: the tty queues it until the
        # shell reads, so it lands as if the user had typed it — visible in the scrollback, editable
        # in history, and gone when they exit it — and reattaching (reload, another view) never
        # repeats it, since only a freshly spawned shell gets here.
        if run !== nothing
            try
                # (Enter is a carriage return. A Unix tty turns a line feed into the same thing; the
                # Windows console hands it on as Ctrl+Enter, which PowerShell's line editor takes as
                # "open a line above": the command sat typed at the prompt and never ran.)
                pty_write(t.pty, Vector{UInt8}(codeunits(run * (Sys.iswindows() ? "\r" : "\n"))))
            catch e
                @warn "terminal: could not type the initial command" error = sprint(showerror, e) # no backtrace: see PinCode.jl
            end
        end
        t.pump = @asynclog begin
            for data in t.pty.output
                # Update scrollback and snapshot the client set UNDER the lock, but do the blocking
                # WebSocket sends OUTSIDE it. Holding t.lock across a send let one slow/stalled
                # client stall every mirror and block attach/detach — and, by wedging the single
                # pump task, back-pressure pty.output until the shell itself froze on write. There
                # is exactly one pump task per terminal, so sends stay ordered without the lock.
                local recipients
                lock(t.lock) do
                    append!(t.scrollback, data)
                    extra = length(t.scrollback) - TERMINAL_SCROLLBACK_LIMIT
                    if extra > 0
                        deleteat!(t.scrollback, 1:extra)
                        t.scrollback_trimmed = true
                    end
                    recipients = collect(t.clients)
                end
                dead = nothing
                for client in recipients
                    try
                        HTTP.WebSockets.send(client, data)
                    catch
                        dead === nothing && (dead = [])
                        push!(dead, client)
                    end
                end
                dead === nothing || lock(t.lock) do
                    for client in dead
                        delete!(t.clients, client)
                    end
                end
            end
            # the output channel closed: the shell exited
            lock(t.lock) do
                for client in collect(t.clients)
                    try
                        # A text frame, like the rest of the attach protocol: the page closes this
                        # terminal's tab, as any terminal does when its shell ends. Without it a page
                        # cannot tell "the shell exited" from "the connection dropped", and said the
                        # second ("still running; reload to reattach") right under the first.
                        HTTP.WebSockets.send(client, """{"exited":true}""")
                        close(client)
                    catch end
                end
                empty!(t.clients)
            end
            lock(COLLAB_TERMINALS_LOCK) do
                get(COLLAB_TERMINALS, tid, nothing) === t && delete!(COLLAB_TERMINALS, tid)
            end
            # Release the pty's OS resources (fd/handles, reap the child) — the shell exiting on
            # its own does NOT go through the explicit pty_close! path anywhere else.
            try
                pty_close!(t.pty)
            catch
            end
            try
                rm(t.paste_dir; recursive=true, force=true)
            catch
            end
        end
        COLLAB_TERMINALS[tid] = t
        return t
    end
end

_terminal_root(root::AbstractString)::String = String(rstrip(String(root), ['/', '\\']))

"""
The terminals that are alive, for a page to show: each one's id and the folder it was started in,
in the order they were opened. With `root`, only that workspace's own: the ones opened from it, and
(for one whose page did not say where it was opened from) the ones started in that folder or below.

The server is the one that knows which terminals exist. A page used to keep the list in its own
browser storage: a second browser, or another tab, showed none of them (they ran unseen), and a tab
that outlived a restart brought every remembered one back as a new shell.

A terminal belongs to the workspace it was opened from, not to wherever its folder is: with a
workspace open on a folder and another on a folder inside it, one hub holds the terminals of both,
and each must list only its own.
"""
function list_terminals(root::Union{Nothing,AbstractString}=nothing)::Vector{Vector{Pair{String,String}}}
    all_of_them = lock(COLLAB_TERMINALS_LOCK) do
        [(t.started, String(tid), t.cwd, t.root) for (tid, t) in COLLAB_TERMINALS]
    end
    asked = root === nothing || isempty(root) ? nothing : _terminal_root(root)
    mine = filter(all_of_them) do (_, _, cwd, opened_from)
        asked === nothing && return true
        isempty(opened_from) || return opened_from == asked
        cwd == asked || startswith(cwd, asked * "/") || startswith(cwd, asked * "\\")
    end
    [["tid" => tid, "cwd" => cwd] for (_, tid, cwd, _) in sort(mine)]
end

"""
What a terminal is running in the foreground right now: the name of the program (`julia`, `claude`,
`vim`), or `nothing` when the shell is at its prompt, when there is no such terminal, or when it
cannot be told. So that closing a terminal can ask first when that would stop something.

It asks the terminal itself which process group has it (`tcgetpgrp`), as terminal programs do: the
shell's own group means "at the prompt". Counting the shell's children instead would take a prompt
theme's background helper, or a shell that is still reading its profile, for a running job.
"""
function terminal_running(tid::AbstractString)::Union{Nothing,String}
    t = lock(COLLAB_TERMINALS_LOCK) do
        get(COLLAB_TERMINALS, String(tid), nothing)
    end
    t === nothing && return nothing
    @static if Sys.iswindows()
        return try
            pty_running_child(t.pty)
        catch
            nothing
        end
    end
    Sys.isunix() || return nothing
    try
        shell = Int(t.pty.child_pid)
        shell > 0 || return nothing
        foreground = Int(ccall(:tcgetpgrp, Cint, (Cint,), t.pty.master_fd))
        (foreground <= 0 || foreground == shell) && return nothing
        name = strip(readchomp(pipeline(ignorestatus(`ps -o comm= -p $foreground`); stderr=devnull)))
        isempty(name) ? "a program" : String(basename(name))
    catch
        nothing
    end
end

"""
Explicitly end the terminal for `tid`: close its shell and free every resource. Used when the
user CLOSES a terminal tab (the × button) — as opposed to just hiding the panel or reloading,
which intentionally leave the shell running for reattach. Idempotent and safe to call for an
unknown tid. Returns whether a live terminal was found and closed.

Detaching a socket (unmount on hide / dock switch / reload) must NOT reach here — only the tab's
delete does — so persistent-shell semantics are preserved for every case except a real close.
"""
function close_terminal!(tid::AbstractString)::Bool
    t = lock(COLLAB_TERMINALS_LOCK) do
        existing = get(COLLAB_TERMINALS, String(tid), nothing)
        existing !== nothing && delete!(COLLAB_TERMINALS, String(tid))
        existing
    end
    t === nothing && return false
    # Drop any still-attached mirror sockets, then tear down the pty. pty_close! EOFs the output
    # channel, which ends the pump task; the pump's own cleanup (idempotent pty_close! + paste-dir
    # removal) then runs. Closing the sockets here is best-effort — the client already unmounted.
    lock(t.lock) do
        for client in collect(t.clients)
            # tell every page showing it that it is gone, so none takes this for a dropped
            # connection and brings the terminal back under the same id
            try HTTP.WebSockets.send(client, """{"exited":true}""") catch end
            try close(client) catch end
        end
        empty!(t.clients)
    end
    try pty_close!(t.pty) catch end
    true
end

"""
End every integrated-terminal shell. Called from the server's `on_shutdown` — the shells are
session leaders (POSIX_SPAWN_SETSID), so they get no SIGHUP from the dying server process and
would otherwise reparent to init and keep running after a stop/restart.
"""
function close_all_terminals!()
    tids = lock(COLLAB_TERMINALS_LOCK) do
        collect(keys(COLLAB_TERMINALS))
    end
    for tid in tids
        try close_terminal!(tid) catch end
    end
    nothing
end

function handle_terminal_websocket(ws, session::ServerSession, query::Dict{String,String})
    tid = get(query, "tid", "default")
    cwd = get(query, "cwd", "")  # the workspace root the client is showing — the shell opens here
    # The client's current geometry, so a NEW shell is born at the right size. Spawning at the
    # 24×80 default and resizing on attach makes ConPTY repaint the whole viewport — which lands
    # a duplicate of the banner/first frame in the client's scrollback on Windows.
    q_rows = tryparse(Int, get(query, "rows", ""))
    q_cols = tryparse(Int, get(query, "cols", ""))
    sane = q_rows !== nothing && q_cols !== nothing && 1 < q_rows < 1000 && 9 < q_cols < 1000
    # `notebook_env=<uuid>`: a terminal that starts by activating that notebook's package
    # environment (issue #29). The server composes the command line — the client never sends
    # shell text — and it only applies when this tid spawns a new shell.
    run = nothing
    nb_id = get(query, "notebook_env", "")
    if !isempty(nb_id)
        uuid = tryparse(UUID, nb_id)
        notebook = uuid === nothing ? nothing : get(session.notebooks, uuid, nothing)
        run = notebook === nothing ? nothing : notebook_env_command(notebook; session)
        if run === nothing && uuid !== nothing
            # Under a hub the notebook lives in the workspace's child (Proxy.jl): ask it for the
            # command it would type — a loopback request, async, the same answer the page saw.
            run = _child_notebook_env_command(session, cwd, string(uuid))
        end
    end
    # `agent=<name>`: a terminal that starts with that agent (`station claude`), which starts it with
    # what it needs to know about this place in its instructions. As above, the page names one of a
    # fixed set and never sends shell text; and it is typed, so the person sees how it was started,
    # can start it the same way by hand, and has their shell back when the agent ends.
    agent = get(query, "agent", "")
    # (an id is letters, digits and dashes: one of ours, or one from the person's own list, which
    # `station` reads; a name it does not know it says so, in the terminal)
    if run === nothing && occursin(r"^[a-z][a-z0-9-]{0,40}$", agent)
        run = "station " * agent
    end
    # `attach=1`: the page is coming back to a terminal it takes to exist (after a reload, a dropped
    # connection, or because the list above named it). When it does not, say that it ended. Starting
    # a shell under its name would bring back, in every page that still showed its tab, a terminal
    # that was closed in another one.
    if get(query, "attach", "") == "1"
        there = lock(COLLAB_TERMINALS_LOCK) do
            existing = get(COLLAB_TERMINALS, tid, nothing)
            existing !== nothing && pty_alive(existing.pty)
        end
        if !there
            try HTTP.WebSockets.send(ws, """{"exited":true}""") catch end
            return
        end
    end
    t = try
        _get_or_create_terminal(session, tid; requested_cwd=(isempty(cwd) ? nothing : cwd),
                                rows=(sane ? q_rows : 24), cols=(sane ? q_cols : 80), run=run,
                                root=get(query, "root", ""))
    catch e
        # Spawn failed (e.g. Windows older than 10 1809 has no ConPTY). Say so plainly instead
        # of letting the socket close into the frontend's "reload to reattach" message.
        msg = "\r\n\e[31m[could not start a shell: $(sprint(showerror, e))]\e[0m\r\n"
        try
            HTTP.WebSockets.send(ws, Vector{UInt8}(codeunits(msg)))
            HTTP.WebSockets.send(ws, """{"failed":true}""")   # nothing to re-attach to: the page does not retry
        catch end
        return
    end

    # Attach: replay recent scrollback so the terminal isn't blank after a refresh, then subscribe.
    #
    # The replay is raw recorded bytes, so it only renders correctly in the EXACT grid it was
    # recorded for — full-screen TUIs (Claude Code, vim) position with absolute cursor moves, and
    # replaying them into a different-sized xterm interleaves/mangles frames ("inception"). So the
    # protocol brackets the replay with two TEXT frames (all normal output is binary, so text is
    # unambiguous): first the pty's current geometry — the client resizes its grid to match BEFORE
    # writing the replay — then a completion marker, after which the client re-fits to its panel
    # and resizes the pty, making the live app repaint cleanly at the new size (tmux semantics).
    lock(t.lock) do
        try
            HTTP.WebSockets.send(ws, """{"rows":$(t.pty.rows),"cols":$(t.pty.cols)}""")
            if !isempty(t.scrollback)
                payload = copy(t.scrollback)
                if t.scrollback_trimmed
                    # the ring rolled over: its first bytes may be the tail of an escape sequence,
                    # which would desync the client's VT parser — start at the next line boundary
                    i = findfirst(==(UInt8('\n')), payload)
                    i !== nothing && i < length(payload) && (payload = payload[i+1:end])
                end
                HTTP.WebSockets.send(ws, payload)
            end
            HTTP.WebSockets.send(ws, """{"replayed":true}""")
        catch end
        push!(t.clients, ws)
    end

    try
        for message in ws
            if message isa String
                if startswith(message, "0:")
                    pty_write(t.pty, String(SubString(message, 3)))
                elseif startswith(message, "1:")
                    parts = split(SubString(message, 3), ',')
                    if length(parts) == 2
                        rows = tryparse(Int, parts[1])
                        cols = tryparse(Int, parts[2])
                        # Floor the size: a hidden/animating client can briefly compute a degenerate
                        # tiny geometry, and resizing the PTY to it reflows the shell to a sliver (the
                        # output then sticks in scrollback). No real terminal is usefully this small.
                        if rows !== nothing && cols !== nothing && 1 < rows < 1000 && 9 < cols < 1000
                            changed = t.pty.rows != rows || t.pty.cols != cols
                            pty_resize!(t.pty, rows, cols)
                            # Tell every OTHER attached client, so no grid can diverge from the pty.
                            # Without this, a resize from any second attachment — a background browser
                            # tab on the same workspace, a second window — reshaped the pty SILENTLY
                            # under the client the user is looking at: the app inside starts drawing
                            # for the new width while that client's grid keeps the old one, and every
                            # redraw-in-place TUI (Claude Code, vim) turns the mismatch into
                            # duplicated/cut-off frame fragments. Reproduced byte-for-byte with two
                            # protocol clients; the frontend already adopts geometry frames whenever
                            # they arrive (its attach handler), so the server side is the whole fix.
                            # The adopting clients echo a same-size resize back, which `changed`
                            # filters — no broadcast loop.
                            if changed
                                lock(t.lock) do
                                    for client in t.clients
                                        client === ws && continue
                                        try
                                            HTTP.WebSockets.send(client, """{"rows":$(rows),"cols":$(cols)}""")
                                        catch
                                        end
                                    end
                                end
                            end
                        end
                    end
                elseif startswith(message, "2:")
                    _handle_paste(t, SubString(message, 3))
                elseif startswith(message, "3:")
                    # the page's answer to a question it was asked: "3:<question id>:<answer>"
                    rest = SubString(message, 3)
                    cut = findfirst(':', rest)
                    if cut !== nothing
                        waiting = lock(() -> get(TERMINAL_QUESTIONS, String(rest[1:prevind(rest, cut)]), nothing), TERMINAL_QUESTIONS_LOCK)
                        waiting === nothing || isready(waiting) || put!(waiting, String(rest[nextind(rest, cut):end]))
                    end
                end
            elseif message isa Vector{UInt8}
                pty_write(t.pty, message)
            end
        end
    catch e
        if !(e isa InterruptException || e isa HTTP.WebSockets.WebSocketError || is_disconnection_exception(e))
            @warn "Terminal websocket failed" error = sprint(showerror, e) # no backtrace: see PinCode.jl
        end
    finally
        # detach only — the shell keeps running for the next attach
        lock(t.lock) do
            delete!(t.clients, ws)
        end
    end
end
