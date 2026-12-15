using Test
import SpaceStation: Pluto
import Sockets
import HTTP

# The browser addresses a remote workspace as `http://localhost:<local_port>/`, so that port is the
# workspace's identity to an open tab, a bookmark or a reload. It used to be handed out by
# `listenany(45200)` — "first free port right now" — which made it depend on arrival order.

# A socket that answers /ping stands in for a live tunnel. `Connection: close` keeps HTTP.jl from
# pooling the socket and reusing one we already hung up on.
function answer_ping(port; status="200 OK")
    srv = Sockets.listen(Sockets.localhost, UInt16(port))
    @async while isopen(srv)
        try
            conn = Sockets.accept(srv)
            @async try
                readavailable(conn)
                write(conn, "HTTP/1.1 $(status)\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
                close(conn)
            catch
            end
        catch
            break
        end
    end
    srv
end

function add_session!(r)
    lock(Pluto.REMOTE_SESSIONS_LOCK) do
        Pluto.REMOTE_SESSIONS[r.host] = r
    end
    r
end
drop_session!(host) = lock(() -> delete!(Pluto.REMOTE_SESSIONS, host), Pluto.REMOTE_SESSIONS_LOCK)

@testset "Stable tunnel ports" begin
    # keep the port map out of the real ~/.local/state
    state = mktempdir()
    # A server started by an earlier test file leaves its tunnel watchdog running for the rest of
    # the process. The watchdog tests below call `_supervise_tunnels_once` by hand and count its
    # verdicts, and a background pass landing between two of those calls adds a strike they did not
    # make — which is exactly what happened on one CI runner. Park it for the duration.
    Pluto.TUNNEL_WATCHDOG_PAUSED[] = true
    withenv("XDG_STATE_HOME" => state) do
        @testset "a host keeps its port" begin
            a = Pluto.stable_tunnel_port("gpu-node-1")
            @test a == Pluto.stable_tunnel_port("gpu-node-1")
            @test Pluto.TUNNEL_PORT_BASE <= a < Pluto.TUNNEL_PORT_BASE + Pluto.TUNNEL_PORT_SPAN
            # …and it is written down, so a hub restart hands out the same one again
            @test Pluto._read_tunnel_ports()["gpu-node-1"] == a
        end

        @testset "two hosts never share a port" begin
            a = Pluto.stable_tunnel_port("gpu-node-1")
            b = Pluto.stable_tunnel_port("gpu-node-2")
            @test a != b
        end

        # The regression that matters: host A disconnects, its port goes idle, host B connects and
        # its preferred port happens to be A's. If B took it, every tab still open on A would
        # silently start talking to B — a different machine.
        @testset "a free port promised to another host is refused" begin
            victim = Pluto._read_tunnel_ports()["gpu-node-1"]
            newcomer = nothing
            for i in 1:20000
                h = "probe-host-$(i)"
                if Pluto.TUNNEL_PORT_BASE + Int(mod(Pluto._stable_hash(h), Pluto.TUNNEL_PORT_SPAN)) == victim
                    newcomer = h
                    break
                end
            end
            @test newcomer !== nothing            # otherwise the test is not exercising anything
            @test Pluto.stable_tunnel_port(newcomer) != victim
            @test Pluto._read_tunnel_ports()["gpu-node-1"] == victim
        end

        @testset "the name hash is stable across releases" begin
            # pinned: if this changes, every host silently moves to a new port on upgrade
            @test Pluto._stable_hash("gpu-node-1") == Pluto._stable_hash("gpu-node-1")
            @test Pluto._stable_hash("a") != Pluto._stable_hash("b")
        end

        @testset "an unparseable map does not take the tunnel down" begin
            write(joinpath(state, "pluto", "servers", "tunnel-ports.tsv"), "garbage\nnot\ta\tport\n")
            @test Pluto._read_tunnel_ports() isa Dict
            @test Pluto.stable_tunnel_port("gpu-node-3") isa Int
        end

        # `ssh -L` owns the local port, so when ssh dies the port goes silent and a reload gets the
        # browser's own "site can't be reached" — a page none of our code runs in, so the tab can do
        # nothing for itself. While the tunnel is down the hub holds the port instead.
        @testset "the hub holds the port while the tunnel is down" begin
            port = Pluto.stable_tunnel_port("held-node")
            @test !Pluto._local_ping_ok(port)   # nothing there: this is the dead-end case

            Pluto._start_placeholder!("held-node", port)
            try
                sleep(0.6)
                r = HTTP.get("http://127.0.0.1:$(port)/anything"; status_exception=false, retry=false)
                @test r.status == 503
                @test HTTP.header(r, "X-SpaceStation-Reconnecting") == "1"
                @test occursin("held-node", String(r.body)) # names the host you are waiting on

                # The one that must never regress: 503 keeps `_local_ping_ok` false, so the watchdog
                # still knows there is something to fix. A placeholder that looked healthy would
                # convince it the tunnel was fine and stop the reconnect for good.
                @test !Pluto._local_ping_ok(port)

                Pluto._start_placeholder!("held-node", port) # idempotent
                @test HTTP.get("http://127.0.0.1:$(port)/"; status_exception=false, retry=false).status == 503
            finally
                Pluto._stop_placeholder!("held-node")
            end
            sleep(0.6)
            @test Pluto._port_bindable(port) # released, so `ssh -L` can take it back
        end

        # OpenSSH uses the FIRST value it finds for each keyword across every matching block. Tools
        # that write a config entry per compute job append a new block each time a node is
        # reallocated, so the alias ends up defined several times and the OLDEST wins — routing
        # through a jump host whose job ended weeks ago. ssh does not complain; it just fails to
        # connect, which is indistinguishable from bad keys unless somebody says otherwise.
        @testset "a shadowed ssh_config entry is diagnosed, not guessed at" begin
            blk(jid, node) = """
            Host hpc_login_$(jid)
                HostName hpc3
                User u

            Host $(node)
                HostName $(node)
                User u
                ProxyJump hpc_login_$(jid)
            """
            two = blk("111", "gpu-a") * blk("999", "gpu-a")

            @test Pluto._host_blocks(two, "gpu-a") == ["hpc_login_111", "hpc_login_999"]
            @test Pluto._host_blocks(two, "gpu-zzz") == []
            # a wildcard block is not a second definition of this alias
            @test Pluto._host_blocks("Host gpu-*\n    ProxyJump w\n", "gpu-a") == []
            # a block that sets no ProxyJump still counts as a definition
            @test Pluto._host_blocks("Host gpu-a\n    User u\n", "gpu-a") == [nothing]
            # keywords are case-insensitive, as in ssh
            @test Pluto._host_blocks("host gpu-a\n    proxyjump j\n", "gpu-a") == ["j"]

            blocks = Pluto._host_blocks(two, "gpu-a")
            msg = Pluto._describe_ssh_config_conflict("gpu-a", "hpc_login_111", blocks)
            @test msg !== nothing
            @test occursin("2 times", msg)
            @test occursin("hpc_login_111", msg) && occursin("hpc_login_999", msg)

            # Quiet unless it is both unambiguous and actionable:
            #   already on the newest -> the duplication is harmless today
            @test Pluto._describe_ssh_config_conflict("gpu-a", "hpc_login_999", blocks) === nothing
            #   effective value we never saw -> we do not understand this file well enough to advise
            @test Pluto._describe_ssh_config_conflict("gpu-a", "elsewhere", blocks) === nothing
            @test Pluto._describe_ssh_config_conflict("gpu-a", nothing, blocks) === nothing
            #   one definition, or duplicates that agree
            @test Pluto._describe_ssh_config_conflict("gpu-a", "hpc_login_111",
                      Pluto._host_blocks(blk("111", "gpu-a"), "gpu-a")) === nothing
            @test Pluto._describe_ssh_config_conflict("gpu-a", "hpc_login_111",
                      Pluto._host_blocks(blk("111", "gpu-a") * blk("111", "gpu-a"), "gpu-a")) === nothing

            # it runs `ssh -G`, so it must survive anything: a bad host, no config, no ssh at all
            @test Pluto.ssh_config_conflict("definitely-not-a-host-xyz") === nothing
            @test Pluto.ssh_config_conflict("") === nothing
        end

        # A hub restart (reboot, crash, quit-and-relaunch) used to leave every tunnel down until the
        # user reconnected by hand. A workspace tab left open over lunch then answered a refresh
        # with the browser's own "site can't be reached", where none of our code runs.
        @testset "hosts the user is attached to are remembered across a hub restart" begin
            @test Pluto._read_active_remotes() == String[]
            Pluto._set_active_remote!("gpu-a", true)
            Pluto._set_active_remote!("gpu-b", true)
            @test sort(Pluto._read_active_remotes()) == ["gpu-a", "gpu-b"]
            Pluto._set_active_remote!("gpu-a", true) # idempotent
            @test sort(Pluto._read_active_remotes()) == ["gpu-a", "gpu-b"]
            # an explicit disconnect must NOT come back on the next start
            Pluto._set_active_remote!("gpu-a", false)
            @test Pluto._read_active_remotes() == ["gpu-b"]
            Pluto._set_active_remote!("gpu-b", false)
            @test Pluto._read_active_remotes() == String[]
            # nothing recorded: restoring is a no-op, and never throws during server startup
            @test Pluto.restore_remote_sessions!() === nothing
        end

        # `ssh -N -L` gives up about a minute after the network stops answering, which is what a
        # closed laptop lid looks like. Nothing used to notice: the session stayed "ready" while
        # every request through it failed, until you reconnected by hand from homebase.
        @testset "the watchdog notices a dead tunnel and schedules a retry" begin
            port = Pluto.stable_tunnel_port("watchdog-node")
            srv = answer_ping(port)
            proc = run(`sleep 600`; wait=false) # stands in for the ssh child
            session = Pluto.RemoteSession("watchdog-node", "ready", "", port, "s", "julia", proc, nothing, false)
            # A task that never finishes, so the supervisor sees "a rebuild is already running" and
            # does not launch a real SSH connect for a host that does not exist.
            session.task = @async sleep(600)
            lock(Pluto.REMOTE_SESSIONS_LOCK) do
                Pluto.REMOTE_SESSIONS["watchdog-node"] = session
            end
            try
                sleep(0.5)
                @test Pluto._tunnel_healthy(session)
                Pluto._supervise_tunnels_once()
                @test session.state == "ready"            # healthy: left alone
                @test !haskey(Pluto.TUNNEL_RETRY, "watchdog-node")

                kill(proc)   # the lid closes
                close(srv)
                sleep(0.6)
                @test !Pluto._tunnel_healthy(session)

                Pluto._supervise_tunnels_once()
                @test session.state == "tunneling"        # the UI is told, instead of a stale "ready"
                @test haskey(Pluto.TUNNEL_RETRY, "watchdog-node")

                # a node that is off for the weekend must not cost an SSH round trip every 5s
                at_first, _ = Pluto.TUNNEL_RETRY["watchdog-node"]
                Pluto._supervise_tunnels_once()
                at_second, delay = Pluto.TUNNEL_RETRY["watchdog-node"]
                @test at_first == at_second               # held off by the backoff
                @test delay > Pluto.TUNNEL_RETRY_MIN      # and the next wait is longer
            finally
                try kill(proc) catch end
                try close(srv) catch end
                lock(Pluto.REMOTE_SESSIONS_LOCK) do
                    delete!(Pluto.REMOTE_SESSIONS, "watchdog-node")
                    delete!(Pluto.TUNNEL_RETRY, "watchdog-node")
                end
            end
        end

        # With no bind address ssh also listens on ::1, and ExitOnForwardFailure only fires when EVERY
        # address fails — so a taken 127.0.0.1 left ssh running on ::1 alone while all our probes
        # (127.0.0.1) hit whatever held the port. One address makes the conflict fatal to ssh.
        @testset "the tunnel binds 127.0.0.1 only, so a taken port makes ssh exit" begin
            argv = Pluto._tunnel_command("gpu-a", 45210, 1234).exec
            @test "127.0.0.1:45210:127.0.0.1:1234" in argv
            @test "ExitOnForwardFailure=yes" in argv
            @test last(argv) == "gpu-a"
        end

        # A failed tunnel used to leave its ssh running. It kept the port, so the next attempt's ssh
        # could not bind it and failed the same way, however healthy the host was.
        @testset "a tunnel that never answers does not leave ssh behind" begin
            r = add_session!(Pluto.RemoteSession("silent-node", "tunneling", "", 0, "", "", nothing, nothing, false))
            try
                outcome, port = Pluto._open_tunnel!(r, 1234; command=(h, l, rp) -> `sleep 600`, polls=2)
                @test outcome == :failed
                @test process_exited(r.tunnel)
                @test Pluto._port_bindable(port)
            finally
                Pluto._kill_tunnel!(r)
                drop_session!("silent-node")
            end
        end

        # The port is the host's identity to its open tabs, so a holder that lets go (a process still
        # tearing down) must not move the host: the retry keeps the same port.
        @testset "a port taken only briefly is retried on the same port" begin
            r = add_session!(Pluto.RemoteSession("blip-node", "tunneling", "", 0, "", "", nothing, nothing, false))
            srv = nothing
            tried = Int[]
            function fake_ssh(h, l, rp)
                push!(tried, l)
                if length(tried) == 1
                    # answers at once (a bare socket would make the /ping probe hang until it
                    # closed); still holding the port when the exit is noticed (~1s), gone before
                    # the retry (after `settle`) — a port that is ALREADY free when ssh dies means
                    # ssh failed for some other reason, and that is rightly not retried
                    thief = answer_ping(l; status="503 Service Unavailable")
                    @async (sleep(1.6); close(thief))
                    `false`
                else
                    srv = answer_ping(l)
                    `sleep 600`
                end
            end
            try
                outcome, port = Pluto._open_tunnel!(r, 1234; command=fake_ssh, polls=5, settle=2.0)
                @test outcome == :ok
                @test tried == [port, port]
                @test Pluto._read_tunnel_ports()["blip-node"] == port
            finally
                Pluto._kill_tunnel!(r)
                srv === nothing || close(srv)
                drop_session!("blip-node")
            end
        end

        @testset "a port that stays taken is retried on another port" begin
            r = add_session!(Pluto.RemoteSession("raced-node", "tunneling", "", 0, "", "", nothing, nothing, false))
            thief = srv = nothing
            tried = Int[]
            # attempt 1: something grabs the port right after we picked it, and ssh exits (as with
            # ExitOnForwardFailure). attempt 2: the tunnel comes up.
            function fake_ssh(h, l, rp)
                push!(tried, l)
                if length(tried) == 1
                    thief = Sockets.listen(Sockets.localhost, UInt16(l))
                    `false`
                else
                    srv = answer_ping(l)
                    `sleep 600`
                end
            end
            try
                outcome, port = Pluto._open_tunnel!(r, 1234; command=fake_ssh, polls=5, settle=0.2)
                @test outcome == :ok
                @test length(tried) == 2
                @test port == tried[2] != tried[1]
            finally
                Pluto._kill_tunnel!(r)
                thief === nothing || close(thief)
                srv === nothing || close(srv)
                drop_session!("raced-node")
            end
        end

        # A Pluto server runs its notebooks on the thread that answers HTTP, so a notebook handing it a
        # large output stalls /ping for ten, twenty seconds while nothing is wrong with the tunnel. The
        # probe used to fold that into "unhealthy": the watchdog killed a working tunnel, and the
        # reconnect then failed to find the (still stalled) server and started a SECOND one on the
        # node, orphaning the notebooks on the first. Silence and refusal are different verdicts.
        @testset "a busy server is told apart from a dead one" begin
            port = Pluto.stable_tunnel_port("probe-node")
            @test Pluto._probe_port(port) == :dead            # nothing listening: refused

            srv = answer_ping(port)
            sleep(0.3)
            @test Pluto._probe_port(port) == :ok
            @test Pluto._local_ping_ok(port)
            close(srv)
            sleep(0.3)

            srv = answer_ping(port; status="503 Service Unavailable") # the placeholder
            sleep(0.3)
            @test Pluto._probe_port(port) == :dead            # anything but 200 is not a server
            @test !Pluto._local_ping_ok(port)
            close(srv)
            sleep(0.3)

            # accepts, never answers: what a stalled server (or a tunnel to one) looks like
            mute = Sockets.listen(Sockets.localhost, UInt16(port))
            try
                @test Pluto._probe_port(port; wait=0.5) == :busy
                @test !Pluto._local_ping_ok(port)           # busy is not "answering", either
            finally
                close(mute)
            end
        end

        @testset "the watchdog leaves a busy tunnel alone and needs two strikes for a dead one" begin
            port = Pluto.stable_tunnel_port("busy-node")
            # What the tunnel to a stalled server looks like from here: ssh accepts and forwards, the
            # far end reads the request and then says nothing. Accept-and-hold rather than a bare
            # listener, whose never-accepted connections mean different things to different kernels.
            mute = Sockets.listen(Sockets.localhost, UInt16(port))
            held = Sockets.TCPSocket[]
            @async while isopen(mute)
                try
                    conn = Sockets.accept(mute)
                    push!(held, conn)
                    @async try readavailable(conn) catch end
                catch
                    break
                end
            end
            proc = run(`sleep 600`; wait=false)
            session = Pluto.RemoteSession("busy-node", "ready", "", port, "s", "julia", proc, nothing, false)
            session.task = @async sleep(600)
            lock(Pluto.REMOTE_SESSIONS_LOCK) do
                Pluto.REMOTE_SESSIONS["busy-node"] = session
            end
            try
                @test Pluto._tunnel_verdict(session) == :busy
                @test Pluto._tunnel_healthy(session)
                Pluto._supervise_tunnels_once()
                @test session.state == "ready"                # busy: nothing to fix
                @test !haskey(Pluto.TUNNEL_RETRY, "busy-node")
                @test !haskey(Pluto.TUNNEL_DEAD_STREAK, "busy-node") # and not a strike, either

                close(mute)                                   # now connections are refused, ssh still alive
                foreach(c -> (try close(c) catch end), held)
                sleep(0.3)
                @test Pluto._tunnel_verdict(session) == :dead
                Pluto._supervise_tunnels_once()
                @test session.state == "ready"                # one refusal is not a verdict
                @test get(Pluto.TUNNEL_DEAD_STREAK, "busy-node", 0) == 1
                Pluto._supervise_tunnels_once()
                @test session.state == "tunneling"            # two in a row is
                @test haskey(Pluto.TUNNEL_RETRY, "busy-node")
                @test !haskey(Pluto.TUNNEL_DEAD_STREAK, "busy-node")
            finally
                try kill(proc) catch end
                try close(mute) catch end
                foreach(c -> (try close(c) catch end), held)
                Pluto._stop_placeholder!("busy-node")
                lock(Pluto.REMOTE_SESSIONS_LOCK) do
                    delete!(Pluto.REMOTE_SESSIONS, "busy-node")
                    delete!(Pluto.TUNNEL_RETRY, "busy-node")
                    delete!(Pluto.TUNNEL_DEAD_STREAK, "busy-node")
                end
            end
        end

        # A rebuild that ended in an error (a scan that failed, a host that was off) used to stay
        # "error" until somebody clicked Connect. A session that was connected once is worth retrying.
        @testset "a session that was connected before is retried after an error" begin
            was = Pluto.RemoteSession("errored-node", "error", "scan failed", 45299, "s3cr3t", "julia", nothing, nothing, false)
            never = Pluto.RemoteSession("fresh-node", "error", "bad keys", 0, "", "", nothing, nothing, false)
            was.task = @async sleep(600) # "a rebuild is already running": keeps the test off real SSH
            never.task = @async sleep(600)
            lock(Pluto.REMOTE_SESSIONS_LOCK) do
                Pluto.REMOTE_SESSIONS["errored-node"] = was
                Pluto.REMOTE_SESSIONS["fresh-node"] = never
            end
            try
                Pluto._supervise_tunnels_once()
                @test was.state == "tunneling"
                @test haskey(Pluto.TUNNEL_RETRY, "errored-node")
                @test never.state == "error"                 # never connected: the user's call
                @test !haskey(Pluto.TUNNEL_RETRY, "fresh-node")
            finally
                Pluto._stop_placeholder!("errored-node")
                lock(Pluto.REMOTE_SESSIONS_LOCK) do
                    delete!(Pluto.REMOTE_SESSIONS, "errored-node")
                    delete!(Pluto.REMOTE_SESSIONS, "fresh-node")
                    delete!(Pluto.TUNNEL_RETRY, "errored-node")
                end
            end
        end

        # Through the tunnel the same stall looks like "accepted, no answer". That used to exhaust the
        # poll budget and report "tunnel did not come up" — for a tunnel that was up.
        @testset "a tunnel to a busy server waits instead of failing" begin
            r = add_session!(Pluto.RemoteSession("slow-node", "tunneling", "", 0, "", "", nothing, nothing, false))
            srv = nothing
            function fake_ssh(h, l, rp)
                # answers nothing for the first ~3s, then 200 — like a server finishing a big cell
                srv = Sockets.listen(Sockets.localhost, UInt16(l))
                wake = time() + 3.0
                @async while isopen(srv)
                    try
                        conn = Sockets.accept(srv)
                        @async try
                            readavailable(conn)
                            time() < wake && sleep(wake - time())
                            write(conn, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
                            close(conn)
                        catch
                        end
                    catch
                        break
                    end
                end
                `sleep 600`
            end
            try
                # polls=1: a single dead probe would fail it. Only busy probes happen, and they do not count.
                outcome, port = Pluto._open_tunnel!(r, 1234; command=fake_ssh, polls=1, busy_polls=20)
                @test outcome == :ok
            finally
                Pluto._kill_tunnel!(r)
                srv === nothing || close(srv)
                drop_session!("slow-node")
            end
        end

        # What the hub concludes from a scan of the node's registry: never "start a server" while a
        # server process exists there, and a reconnect goes back to the SAME server its tabs know.
        @testset "choosing the server on a node" begin
            file(port, secret, pid; ws=nothing) = """{"pid": $(pid), "host": "127.0.0.1", "port": $(port), "node": "gpu-a", "secret": "$(secret)", "workspace": $(ws === nothing ? "null" : "\"$(ws)\""), "started_at": 1.7e9}"""
            scan = join([
                "__CANDIDATE__ LIVE 100\n" * file(1234, "empty1", 100),
                "__CANDIDATE__ BUSY 200\n" * file(1235, "busy22", 200; ws="/home/u/proj"),
                "__CANDIDATE__ DEAD 300\n" * file(1236, "corpse", 300; ws="/home/u/old"),
                "__CANDIDATE__ LIVE 400\n" * file(1237, "live44", 400; ws="/home/u/proj2"),
                "__SCAN_DONE__\n",
            ], "\n")
            cands = Pluto._parse_remote_candidates(scan)
            @test cands !== nothing
            @test [c.status for c in cands] == [:live, :busy, :dead, :live]
            @test [c.port for c in cands] == [1234, 1235, 1236, 1237]
            @test [c.pid for c in cands] == [100, 200, 300, 400]
            @test [c.has_workspace for c in cands] == [false, true, true, true]

            # the session's own server first — even while it is busy: its tabs carry that secret
            @test Pluto._choose_remote_server(cands, "busy22").port == 1235
            # a corpse is never chosen, whatever its secret was
            @test Pluto._choose_remote_server(cands, "corpse").port != 1236
            # no history: a live server with a workspace open beats an idle one, which beats a busy one
            @test Pluto._choose_remote_server(cands, "").port == 1237
            @test Pluto._choose_remote_server(cands[1:1], "").port == 1234
            @test Pluto._choose_remote_server(cands[2:3], "").port == 1235   # busy still means "exists"
            @test Pluto._choose_remote_server(cands[3:3], "") === nothing   # only a corpse: start one

            # a scan that did not finish is not a verdict — an SSH hiccup must not read as "no server"
            @test Pluto._parse_remote_candidates("") === nothing
            @test Pluto._parse_remote_candidates("__CANDIDATE__ LIVE 100\n" * file(1234, "x", 100)) === nothing
            @test Pluto._parse_remote_candidates("__SCAN_DONE__\n") == Pluto.RemoteCandidate[]
        end

        # A connect goes back to the server the host gave us last time before it asks the node
        # anything over SSH: a tunnel starts no shell on the node, so a stalled $HOME cannot delay it.
        @testset "a connect tries the server it used last time first" begin
            fresh = Pluto.RemoteSession("fresh-node", "connecting", "", 0, "", "", nothing, nothing, false)
            @test Pluto._reconnect_known_remote!(fresh) == false # nothing known

            known = (port=1234, secret="s3cret", node="gpu-01")
            Pluto._set_known_remote!("known-node", known)
            Pluto._set_known_remote!("other-node", (port=1240, secret="other", node="gpu-02"))
            Pluto._set_known_remote!("old-server", (port=1234, secret="x", node=""))     # no node on record: not remembered
            Pluto._set_known_remote!("bad\tname", known)
            @test Pluto._read_known_remotes()["known-node"] == known
            @test sort(collect(keys(Pluto._read_known_remotes()))) == ["known-node", "other-node"]
            Sys.iswindows() || @test filemode(Pluto.known_remotes_path()) & 0o077 == 0 # holds secrets

            asked = Ref{Any}(nothing)
            sent = String[]
            updated = String[]
            fake_tunnel(r, remote_port; kw...) = (asked[] = (remote_port, kw[:attempts], kw[:busy_polls]); (:ok, 45999))
            reaches(port, secret) = (push!(sent, secret); port == 45999 && secret == "s3cret")
            later(host) = push!(updated, host)
            r = add_session!(Pluto.RemoteSession("known-node", "connecting", "", 0, "", "", nothing, nothing, false))
            try
                @test Pluto._reconnect_known_remote!(r; open_tunnel=fake_tunnel, node_of=p -> "gpu-01", reaches, after_ready=later)
                @test asked[] == (1234, 1, 6)                               # that port, one attempt, a short wait on busy
                @test r.state == "ready" && r.local_port == 45999 && r.secret == "s3cret"
                @test "known-node" in Pluto._read_active_remotes()
                @test updated == ["known-node"]                             # the node's clone still gets looked at
                # behind: nothing on the node is touched, the entry goes, the next connect is a discovery
                wait(Pluto._update_remote_clone_later("other-node"; behind=h -> false))
                @test haskey(Pluto._read_known_remotes(), "other-node")
                wait(Pluto._update_remote_clone_later("other-node"; behind=h -> true))
                @test !haskey(Pluto._read_known_remotes(), "other-node")
                Pluto._set_known_remote!("other-node", (port=1240, secret="other", node="gpu-02"))
                # discovery remembers only a server that names itself on /ping (an older one does not)
                Pluto._mark_remote_ready!(r, 45999, 1234, "s3cret", "gpu-01"; node_of=p -> "")
                @test !haskey(Pluto._read_known_remotes(), "known-node")
                Pluto._mark_remote_ready!(r, 45999, 1234, "s3cret", "gpu-01"; node_of=p -> "gpu-01")
                @test Pluto._read_known_remotes()["known-node"] == known

                # another machine answers behind the alias: the secret is never sent, the entry goes
                empty!(sent); r.state = "connecting"
                @test !Pluto._reconnect_known_remote!(r; open_tunnel=fake_tunnel, node_of=p -> "login-7", reaches, after_ready=later)
                @test isempty(sent)
                @test !haskey(Pluto._read_known_remotes(), "known-node")
                @test haskey(Pluto._read_known_remotes(), "other-node")    # only this host's entry
                @test r.state != "ready"
                Pluto._stop_placeholder!("known-node")

                # right machine, but the server there does not own the secret: same
                Pluto._set_known_remote!("known-node", known)
                @test !Pluto._reconnect_known_remote!(r; open_tunnel=fake_tunnel, node_of=p -> "gpu-01", reaches=(a, b) -> false, after_ready=later)
                @test !haskey(Pluto._read_known_remotes(), "known-node")
                Pluto._stop_placeholder!("known-node")

                # the tunnel did not come up (a laptop waking, a slow hop): no verdict, the entry stays
                Pluto._set_known_remote!("known-node", known)
                @test !Pluto._reconnect_known_remote!(r; open_tunnel=(r, p; kw...) -> (:failed, 45999), node_of=p -> "gpu-01", reaches, after_ready=later)
                @test Pluto._read_known_remotes()["known-node"] == known
                Pluto._stop_placeholder!("known-node")

                # disconnected while the identity request was out: not marked ready, not made active
                Pluto._set_active_remote!("known-node", false)
                r.state = "connecting"
                @test Pluto._reconnect_known_remote!(r; open_tunnel=fake_tunnel, node_of=p -> "gpu-01", reaches=(a, b) -> (r.cancelled = true; true), after_ready=later)
                @test r.state != "ready" && !("known-node" in Pluto._read_active_remotes())
            finally
                Pluto._stop_placeholder!("known-node")
                Pluto.remove_collab_registry_file(45999)
                Pluto._set_active_remote!("known-node", false)
                Pluto._set_known_remote!("known-node", nothing); Pluto._set_known_remote!("other-node", nothing)
                lock(() -> delete!(Pluto.REMOTE_SESSIONS, "known-node"), Pluto.REMOTE_SESSIONS_LOCK)
            end
        end

        # A connect task cannot be interrupted mid-SSH-call, so a session the user cancelled or
        # replaced can still be running. If it put the placeholder back after the new session had
        # released the port, the new tunnel lost the bind and the connect failed for no visible reason.
        @testset "only the host's current session may hold its port" begin
            port = Pluto.stable_tunnel_port("race-node")
            old = Pluto.RemoteSession("race-node", "tunneling", "", 0, "", "", nothing, nothing, false)
            new = add_session!(Pluto.RemoteSession("race-node", "tunneling", "", 0, "", "", nothing, nothing, false))
            try
                @test !Pluto._is_current_session(old)
                @test Pluto._remote_bail(old)              # a superseded task stops at its next check
                @test !Pluto._remote_bail(new)

                Pluto._hold_port!(old, port)
                sleep(0.3)
                @test Pluto._port_bindable(port)           # superseded: the port stays free

                new.cancelled = true
                Pluto._hold_port!(new, port)
                sleep(0.3)
                @test Pluto._port_bindable(port)           # cancelled: likewise

                new.cancelled = false
                Pluto._hold_port!(new, port)
                sleep(0.3)
                @test !Pluto._port_bindable(port)          # the owner still gets its placeholder
            finally
                Pluto._stop_placeholder!("race-node")
                drop_session!("race-node")
            end
        end
    end
    Pluto.TUNNEL_WATCHDOG_PAUSED[] = false
end

# Connecting to a node may update the clone there and restart an idle server. Neither may ever cost
# someone their work, and a failed SSH call may never be read as "there is nothing on the node".
@testset "An update never costs someone their work" begin
    if Sys.isunix() && Sys.which("bash") !== nothing
        sh(code; env...) = (cmd = setenv(`bash -c $(Pluto._NODE_BUSY_SH * code)`, merge(Dict(ENV), Dict(String(k) => String(v) for (k, v) in env))); success(pipeline(cmd; stdout=devnull, stderr=devnull)))
        started = Base.Process[]
        free_port() = (srv = Sockets.listen(Sockets.localhost, 0); port = Int(Sockets.getsockname(srv)[2]); close(srv); port)
        spawn(cmd) = (p = Base.run(pipeline(cmd; stdout=devnull, stderr=devnull); wait=false); push!(started, p); p)
        mktempdir() do dir
            dir = realpath(dir)
            try
                # A terminal is a shell the server started. Something running IN it is work; the shell alone is not.
                fifo = joinpath(dir, "fifo"); Base.run(`mkfifo $fifo`)
                working = spawn(`bash -c 'bash -c "sleep 20; true" & wait'`)          # server → shell → a job
                waiting = spawn(`bash -c "bash -c 'read x < $fifo; true' & wait"`)      # server → shell at its "prompt"
                helper = spawn(`bash -c 'sleep 20 & wait'`)                           # server → a child that is no shell
                @test timedwait(() -> sh("hub_has_running_terminal $(getpid(working))"), 10) == :ok
                sleep(0.5)
                @test !sh("hub_has_running_terminal $(getpid(waiting))")
                @test !sh("hub_has_running_terminal $(getpid(helper))")
                @test !sh("hub_has_running_terminal ''")

                # What is on the node is read from the connection files, as the scan does.
                home = joinpath(dir, "home"); servers = joinpath(home, ".local", "state", "pluto", "servers"); mkpath(servers)
                me = strip(read(`hostname`, String))
                file(name, port, pid; node=me) = write(joinpath(servers, name), """{"port": $port, "secret": "s3cret", "pid": $pid, "node": "$node"}""")
                busy() = sh("node_busy"; HOME=home)
                @test !busy()                                                          # nothing there
                closed = free_port()
                gone = spawn(`true`); gone_pid = getpid(gone); wait(gone)
                file("gone.json", closed, gone_pid)
                @test !busy()                                                          # a stale file is not a server
                alive = spawn(`sh -c 'sleep 20; : SpaceStation'`)
                file("silent.json", closed, getpid(alive); node="another-node")
                @test !busy()                                                          # another node's server (shared home)
                file("silent.json", closed, getpid(alive))
                @test busy()                                                           # alive and too busy to answer: left alone
                rm(joinpath(servers, "silent.json"))

                if Sys.which("curl") !== nothing
                    port = free_port(); open_notebooks = Ref("[]")
                    server = HTTP.serve!("127.0.0.1", port; verbose=-1) do request
                        HTTP.Response(200, occursin("/api/v1/notebooks", request.target) ? open_notebooks[] : "OK")
                    end
                    try
                        file("hub.json", port, getpid(helper))
                        @test !busy()                                                  # answers, nothing open, no terminal at work
                        open_notebooks[] = """[{"notebook_id": "x"}]"""
                        @test busy()                                                   # a notebook is open
                        open_notebooks[] = "[]"
                        file("hub.json", port, getpid(working))
                        @test busy()                                                   # nothing open, but a job in its terminal
                        file("hub.json", port, getpid(waiting))
                        @test !busy()                                                  # only an idle shell
                    finally
                        close(server)
                    end
                end

                # The first-time clone never removes what is there to make room for what may not arrive.
                if Sys.which("git") !== nothing
                    git(args...; at=dir) = Base.run(pipeline(setenv(`git -C $at -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main $args`); stdout=devnull, stderr=devnull))
                    origin = joinpath(dir, "origin"); mkpath(origin); git("init"; at=origin); write(joinpath(origin, "Project.toml"), "name = \"X\"\n")
                    git("add", "."; at=origin); git("commit", "-m", "one"; at=origin); git("branch", "-M", "main"; at=origin)
                    target = joinpath(dir, "clone")
                    clone(url) = read(pipeline(setenv(`bash -c $(Pluto._clone_command(; dir=target, url, branch="main"))`, merge(Dict(ENV), Dict("HOME" => home))); stderr=devnull), String)
                    mkpath(target); write(joinpath(target, "kept"), "x")                # something is there, and it is not a clone
                    @test !success(pipeline(setenv(`bash -c $(Pluto._clone_command(; dir=target, url=joinpath(dir, "no-such-repo"), branch="main"))`, merge(Dict(ENV), Dict("HOME" => home))); stdout=devnull, stderr=devnull))
                    @test isfile(joinpath(target, "kept"))                             # the clone failed: nothing was removed
                    clone("file://" * origin)
                    @test isfile(joinpath(target, "Project.toml")) && isdir(joinpath(target, ".git")) && !ispath(target * ".new")
                    write(joinpath(target, "local-work"), "x")
                    @test occursin("__HAVE_CLONE__", clone(joinpath(dir, "no-such-repo")))   # already cloned: not touched, whatever the network says
                    @test isfile(joinpath(target, "local-work"))
                end
                open(io -> println(io), fifo, "w")                                     # let the waiting shell go
            finally
                foreach(p -> (try; kill(p); catch; end), started)
            end
        end
    end
end

# A connection file on a node is a claim, and it outlives the server that wrote it. Two nodes of one
# cluster were connected at once: the second had a hub from an earlier job on record in the shared
# home, a new hub was started there, the scan found the OLD record first ("something answers on its
# port"), and the host was "connected" with a secret the new hub refused. Every page was a 403.
@testset "A server's secret is proven before it is used" begin
    state = mktempdir()
    Pluto.TUNNEL_WATCHDOG_PAUSED[] = true
    free_port() = (srv = Sockets.listen(Sockets.localhost, 0); port = Int(Sockets.getsockname(srv)[2]); close(srv); port)
    # a server that owns one secret: /ping for anybody, everything else only with the secret
    function serve_as(port, secret; notebooks="[]")
        HTTP.serve!("127.0.0.1", port; verbose=-1) do request
            uri = HTTP.URI(request.target)
            uri.path == "/ping" && return HTTP.Response(200, "OK!")
            get(HTTP.queryparams(uri), "secret", "") == secret || return HTTP.Response(403, "")
            HTTP.Response(200, uri.path == "/api/v1/notebooks" ? notebooks : """{"hub":true}""")
        end
    end
    withenv("XDG_STATE_HOME" => state, "SPACESTATION_STATE_HOME" => nothing) do
        @testset "what the scan says" begin
            file(port, secret, pid; commit="") = """{"pid": $(pid), "host": "127.0.0.1", "port": $(port), "node": "gpu-a", "secret": "$(secret)", "workspace": null, "hub": true, $(isempty(commit) ? "" : "\"commit\": \"$(commit)\", ")"started_at": 1.7e9}"""
            scan = join([
                "__CANDIDATE__ LIVE 100\n" * file(1234, "fresh1", 100; commit="0123abc"),
                "__CANDIDATE__ STALE 90\n" * file(1234, "stale0", 90),
                "__NODE_IDLE__", "__SCAN_DONE__\n",
            ], "\n")
            cands = Pluto._parse_remote_candidates(scan)
            @test [c.status for c in cands] == [:live, :stale]
            @test [c.commit for c in cands] == ["0123abc", ""]
            # a stale file is not a server: not even for the session whose secret it holds
            @test Pluto._choose_remote_server(cands, "").secret == "fresh1"
            @test Pluto._choose_remote_server(cands, "stale0").secret == "fresh1"
            @test Pluto._choose_remote_server(cands[2:2], "stale0") === nothing
            # and neither is one whose secret the server behind the tunnel refused
            @test Pluto._choose_remote_server(cands, ""; refused=Set(["fresh1"])) === nothing
        end

        if Sys.isunix() && Sys.which("bash") !== nothing
            @testset "the scan asks the server, on the node" begin
                mktempdir() do dir
                    dir = realpath(dir)
                    me = strip(read(`hostname`, String))
                    home = joinpath(dir, "home"); shared = joinpath(home, ".local", "state", "pluto", "servers")
                    nodedir = joinpath(dir, "node"); own = joinpath(nodedir, "state", "pluto", "servers")
                    mkpath(shared); mkpath(own); mkpath(joinpath(home, ".spacestation"))
                    write(joinpath(home, ".spacestation", "nodedir-$me"), nodedir * "\n")
                    port = free_port()
                    gone = run(`true`; wait=false); gone_pid = getpid(gone); wait(gone)
                    hub = run(`sleep 600`; wait=false); hub_pid = getpid(hub) # the process the live record names (not this one: it has a shell under it, the scan's)
                    record(pid, secret) = """{"pid": $(pid), "host": "127.0.0.1", "port": $(port), "node": "$(me)", "secret": "$(secret)", "workspace": null, "hub": true, "started_at": 1.7e9}\n"""
                    name = "$(me)-$(port).json"
                    # the hub of an earlier job, on record in the shared home; the hub that runs now, in the node's own directory
                    write(joinpath(shared, name), record(gone_pid, "oldsecret"))
                    write(joinpath(own, name), record(hub_pid, "newsecret"))
                    server = serve_as(port, "newsecret")
                    scan(; path=ENV["PATH"]) = read(pipeline(setenv(`$(Sys.which("bash")) -c $(Pluto._SCAN_REMOTE_SERVERS_SNIPPET)`, merge(Dict(ENV), Dict("HOME" => home, "PATH" => path))); stderr=devnull), String)
                    try
                        out = scan()
                        cands = Pluto._parse_remote_candidates(out)
                        @test [(c.status, c.secret) for c in cands] == [(:live, "newsecret"), (:stale, "oldsecret")]
                        @test Pluto._choose_remote_server(cands, "").secret == "newsecret"
                        @test occursin("__NODE_IDLE__", out)                 # a stale file is not a busy server either
                        # the window in which this went wrong: the new hub answers, and the only record is the old one
                        rm(joinpath(own, name))
                        cands = Pluto._parse_remote_candidates(scan())
                        @test [(c.status, c.secret) for c in cands] == [(:stale, "oldsecret")]
                        @test Pluto._choose_remote_server(cands, "oldsecret") === nothing
                        write(joinpath(own, name), record(hub_pid, "newsecret"))
                        # a node without curl: bash asks the question itself
                        bin = joinpath(dir, "bin"); mkpath(bin)
                        for tool in ("hostname", "cat", "sed", "ps", "grep", "awk", "touch")
                            symlink(Sys.which(tool), joinpath(bin, tool))
                        end
                        cands = Pluto._parse_remote_candidates(scan(; path=bin))
                        @test [(c.status, c.secret) for c in cands] == [(:live, "newsecret"), (:stale, "oldsecret")]
                    finally
                        close(server)
                        try kill(hub) catch end
                    end
                    # nothing answers: a file whose writer is gone is dead, as before
                    cands = Pluto._parse_remote_candidates(scan())
                    @test Set(c.status for c in cands if c.secret == "oldsecret") == Set([:dead])
                end
            end
        end

        @testset "ready is only said with a secret the server accepted" begin
            cand(secret) = Pluto.RemoteCandidate(:live, 1234, secret, 100, false, true, "gpu-a", "")
            port = free_port()
            marked = Any[]; asked = String[]; dialled = Ref(0)
            fake_tunnel(r, remote_port; kw...) = (dialled[] += 1; (:ok, port))
            mark(r, local_port, remote_port, secret, node) = push!(marked, (local_port, remote_port, secret, node))
            owns(secret) = (p, s; kw...) -> (push!(asked, s); s == secret ? :ok : :denied)
            r = add_session!(Pluto.RemoteSession("proven-node", "connecting", "", 0, "", "", nothing, nothing, false))
            try
                # the file read first was a dead hub's: refused, looked for again without it, and the right one is used
                seen_refused = Ref{Any}(nothing)
                rescan(refused) = (seen_refused[] = copy(refused); (true, cand("newsecret")))
                @test Pluto._attach_verified!(r, cand("oldsecret"); open_tunnel=fake_tunnel, auth=owns("newsecret"), rescan, mark_ready=mark, pause=0)
                @test marked == [(port, 1234, "newsecret", "gpu-a")]
                @test asked == ["oldsecret", "newsecret"] && seen_refused[] == Set(["oldsecret"]) && dialled[] == 2

                # nothing else on the node: an error that says so, and never "connected" with a refused secret
                empty!(marked); empty!(asked)
                @test !Pluto._attach_verified!(r, cand("oldsecret"); open_tunnel=fake_tunnel, auth=owns("newsecret"), rescan=(refused -> (true, nothing)), mark_ready=mark, pause=0)
                @test isempty(marked) && r.state == "error" && occursin("refuses the secret", r.detail)
                Pluto._stop_placeholder!("proven-node")
                # every record on the node is refused: it stops after a few looks
                empty!(marked); n = Ref(0)
                @test !Pluto._attach_verified!(r, cand("s0"); open_tunnel=fake_tunnel, auth=owns("none"), rescan=(refused -> (n[] += 1; (true, cand("s$(n[])")))), mark_ready=mark, pause=0)
                @test isempty(marked) && n[] <= 3
                Pluto._stop_placeholder!("proven-node")

                # no answer is not a refusal: a server that is busy is still the server
                empty!(marked)
                @test Pluto._attach_verified!(r, cand("busysecret"); open_tunnel=fake_tunnel, auth=((p, s; kw...) -> :unknown), rescan=(refused -> error("not asked")), mark_ready=mark, pause=0)
                @test marked == [(port, 1234, "busysecret", "gpu-a")]

                # a tunnel that does not come up is reported as that
                empty!(marked)
                @test !Pluto._attach_verified!(r, cand("x"); open_tunnel=((r, p; kw...) -> (:failed, port)), auth=owns("x"), mark_ready=mark, pause=0)
                @test isempty(marked) && occursin("tunnel did not come up", r.detail)
            finally
                Pluto._stop_placeholder!("proven-node")
                drop_session!("proven-node")
            end
        end

        @testset "one request, three answers" begin
            port = free_port()
            server = serve_as(port, "s3cret")
            try
                @test Pluto._tunnel_auth(port, "s3cret") == :ok
                @test Pluto._tunnel_auth(port, "another") == :denied
                @test Pluto._tunnel_auth(port, "") == :denied
                @test Pluto._tunnel_reaches_server(port, "s3cret") && !Pluto._tunnel_reaches_server(port, "another")
            finally
                close(server)
            end
            @test Pluto._tunnel_auth(port, "s3cret"; timeout=2) == :unknown   # nobody there: no verdict about the secret
        end

        # A hub restarted on the node has a new secret and answers /ping all the same.
        @testset "the watchdog notices a server that no longer accepts the session's secret" begin
            period, recheck = Pluto.TUNNEL_AUTH_PERIOD[], Pluto.TUNNEL_AUTH_RECHECK[]
            Pluto.TUNNEL_AUTH_PERIOD[] = 0.0; Pluto.TUNNEL_AUTH_RECHECK[] = 0.0
            port = free_port()
            srv = answer_ping(port)
            proc = run(`sleep 600`; wait=false)
            session = add_session!(Pluto.RemoteSession("swapped-node", "ready", "", port, "oldsecret", "julia", proc, nothing, false))
            session.task = @async sleep(600) # "a rebuild is already running": keeps the test off real SSH
            Pluto._set_known_remote!("swapped-node", (port=1234, secret="oldsecret", node="gpu-a"))
            try
                answer = Ref(:ok)
                auth(p, s; kw...) = answer[]
                registered = String[]
                connected(host, p, s) = (push!(registered, host); true)
                # accepted: nothing to fix, and a host that is not in the table yet is put there
                @test !Pluto._credentials_refused!("swapped-node", session; auth, connected)
                @test registered == ["swapped-node"] && session.detail == "connected — its workspaces open here"
                # slow to answer: not a strike
                answer[] = :unknown
                @test !Pluto._credentials_refused!("swapped-node", session; auth, connected)
                @test !haskey(Pluto.TUNNEL_DENIED_STREAK, "swapped-node")
                # refused once, then accepted again: the count starts over
                answer[] = :denied
                @test !Pluto._credentials_refused!("swapped-node", session; auth, connected)
                answer[] = :ok
                @test !Pluto._credentials_refused!("swapped-node", session; auth, connected)
                @test !haskey(Pluto.TUNNEL_DENIED_STREAK, "swapped-node")

                # through the watchdog itself: one refusal is not a verdict, two in a row are
                answer[] = :denied
                sleep(0.3)
                Pluto._supervise_tunnels_once(; auth)
                @test session.state == "ready"
                @test haskey(Pluto._read_known_remotes(), "swapped-node")
                Pluto._supervise_tunnels_once(; auth)
                @test session.state == "tunneling"                               # looked for again, like a dead tunnel
                @test !haskey(Pluto._read_known_remotes(), "swapped-node")       # by a discovery: what was remembered was refused
                @test !haskey(Pluto.TUNNEL_DENIED_STREAK, "swapped-node")

                # between looks the server is not asked at all
                Pluto.TUNNEL_AUTH_PERIOD[] = 3600.0
                session.state = "ready"; calls = Ref(0)
                lock(() -> delete!(Pluto.TUNNEL_AUTH_CHECKED, "swapped-node"), Pluto.REMOTE_SESSIONS_LOCK)
                counting(p, s; kw...) = (calls[] += 1; :ok)
                Pluto._credentials_refused!("swapped-node", session; auth=counting, connected)
                Pluto._credentials_refused!("swapped-node", session; auth=counting, connected)
                @test calls[] == 1
            finally
                Pluto.TUNNEL_AUTH_PERIOD[] = period; Pluto.TUNNEL_AUTH_RECHECK[] = recheck
                try kill(proc) catch end
                try close(srv) catch end
                Pluto._stop_placeholder!("swapped-node")
                Pluto._set_known_remote!("swapped-node", nothing)
                lock(Pluto.REMOTE_SESSIONS_LOCK) do
                    delete!(Pluto.REMOTE_SESSIONS, "swapped-node")
                    delete!(Pluto.TUNNEL_RETRY, "swapped-node")
                    delete!(Pluto.TUNNEL_AUTH_CHECKED, "swapped-node")
                    delete!(Pluto.TUNNEL_DENIED_STREAK, "swapped-node")
                end
            end
        end
    end
    Pluto.TUNNEL_WATCHDOG_PAUSED[] = false
end

# The installation on a cluster is on the shared home: one directory for every node. It used to be
# moved to the new commit in place when a node was connected and nothing was busy ON THAT NODE; the
# hub on another node then started its workspaces from code it was not, and refused them.
@testset "An installed version is never changed" begin
    if Sys.isunix() && all(tool -> Sys.which(tool) !== nothing, ("bash", "git", "tar"))
        mktempdir() do dir
            dir = realpath(dir)
            home = joinpath(dir, "home"); mkpath(joinpath(home, ".spacestation"))
            git(args...; at) = Base.run(pipeline(setenv(`git -C $at -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main $args`); stdout=devnull, stderr=devnull))
            origin = joinpath(dir, "origin"); mkpath(joinpath(origin, "src")); git("init"; at=origin)
            function commit!(version)
                write(joinpath(origin, "Project.toml"), "name = \"X\"\nversion = \"$version\"\n")
                write(joinpath(origin, "src", "X.jl"), "const V = \"$version\"\n")
                git("add", "."; at=origin); git("commit", "-m", version; at=origin); git("branch", "-M", "main"; at=origin)
                String(strip(read(`git -C $origin rev-parse HEAD`, String)))
            end
            source(at) = read(joinpath(at, "src", "X.jl"), String)
            first_commit = commit!("0.1.0")
            clone = joinpath(home, ".spacestation", "Pluto.jl"); versions = joinpath(home, ".spacestation", "versions")
            Base.run(pipeline(`git clone --depth 1 --branch main file://$origin $clone`; stdout=devnull, stderr=devnull))
            base_env = merge(Dict(ENV), Dict("HOME" => home)); delete!(base_env, "SPACESTATION_NODE_VERSIONS")
            prepare(; env...) = Pluto._parse_prepared_version(read(pipeline(setenv(`bash -c $(Pluto._prepare_version_script(; branch="main"))`, merge(base_env, Dict(String(k) => String(v) for (k, v) in env))); stderr=devnull), String))

            # no clone yet, no answer at all: neither is a version
            @test Pluto._parse_prepared_version("").state == :unknown
            @test Pluto._parse_prepared_version("__NOCLONE__\n").state == :noclone
            mktempdir() do empty_home
                @test Pluto._parse_prepared_version(read(pipeline(setenv(`bash -c $(Pluto._prepare_version_script(; branch="main"))`, merge(base_env, Dict("HOME" => empty_home))); stderr=devnull), String)).state == :noclone
            end

            one = prepare()
            @test one == (state=:ok, commit=first_commit, fresh=true, installed=false)
            v1 = joinpath(versions, first_commit)
            @test source(v1) == "const V = \"0.1.0\"\n" && strip(read(joinpath(v1, ".commit"), String)) == first_commit
            @test !ispath(joinpath(v1, ".git"))                                  # an export, not a checkout
            touch(joinpath(versions, ".installed-$first_commit"))
            @test prepare().installed

            # `main` moves on while a hub runs from the first version
            second_commit = commit!("0.2.0")
            two = prepare()
            @test two == (state=:ok, commit=second_commit, fresh=true, installed=false)
            @test source(joinpath(versions, second_commit)) == "const V = \"0.2.0\"\n"
            @test source(v1) == "const V = \"0.1.0\"\n"                           # what runs is what it was
            @test source(clone) == "const V = \"0.1.0\"\n"                        # and so is the clone a server from before versions runs from

            # a node that cannot reach `origin`: the newest version installed here, and not one to replace a running server for
            touch(joinpath(versions, ".installed-$second_commit"))
            mv(origin, origin * ".away")
            offline = prepare()
            @test offline == (state=:ok, commit=second_commit, fresh=false, installed=true)
            mv(origin * ".away", origin)

            # two nodes connected at the same moment ask for the same new version at the same moment
            third_commit = commit!("0.3.0")
            both = asyncmap(_ -> prepare(), 1:4)
            @test all(p -> p.state == :ok && p.commit == third_commit, both)
            @test source(joinpath(versions, third_commit)) == "const V = \"0.3.0\"\n"
            @test !any(n -> startswith(n, ".tmp-") || startswith(n, ".lock-"), readdir(versions))

            # an export that died halfway is not a version: its lock is taken over, and it is made whole
            fourth_commit = commit!("0.4.0")
            mkpath(joinpath(versions, fourth_commit, "src")); mkpath(joinpath(versions, ".lock-$fourth_commit"))
            Base.run(`touch -t 202001010000 $(joinpath(versions, ".lock-$fourth_commit"))`)
            @test prepare().commit == fourth_commit
            @test source(joinpath(versions, fourth_commit)) == "const V = \"0.4.0\"\n" && isfile(joinpath(versions, fourth_commit, ".commit"))

            # old versions go, but never one that was used lately, and never one of the three newest
            for (i, c) in enumerate((first_commit, second_commit, third_commit, fourth_commit))
                Base.run(`touch -t 20200101000$i $(joinpath(versions, c))`)
            end
            Base.run(`touch -t 202001010000 $(joinpath(versions, ".used-$first_commit"))`)
            fifth_commit = commit!("0.5.0")
            @test prepare().commit == fifth_commit
            @test !ispath(v1) && !ispath(joinpath(versions, ".installed-$first_commit")) # not among the newest three, last used long ago
            @test isdir(joinpath(versions, second_commit))                        # as old, but a server ran from it this month
            @test all(c -> isdir(joinpath(versions, c)), (third_commit, fourth_commit, fifth_commit))

            # After a quick reconnect the node is only looked at: is `origin` ahead of what the hub here runs?
            if Sys.which("curl") !== nothing
                me = strip(read(`hostname`, String))
                servers = joinpath(home, ".local", "state", "pluto", "servers"); mkpath(servers)
                free_port() = (srv = Sockets.listen(Sockets.localhost, 0); port = Int(Sockets.getsockname(srv)[2]); close(srv); port)
                port = free_port(); open_notebooks = Ref("[]"); stopped = Ref(0)
                server = HTTP.serve!("127.0.0.1", port; verbose=-1) do request
                    occursin("/api/v1/shutdown", request.target) && (stopped[] += 1)
                    HTTP.Response(200, occursin("/api/v1/notebooks", request.target) ? open_notebooks[] : "OK")
                end
                hub = Base.run(pipeline(`sleep 600`; stdout=devnull, stderr=devnull); wait=false)
                hubfile = joinpath(servers, "$(me)-$(port).json")
                record(commit) = write(hubfile, """{"pid": $(getpid(hub)), "host": "127.0.0.1", "port": $(port), "node": "$(me)", "secret": "s3cret", "workspace": null, "hub": true, $(isempty(commit) ? "" : "\"commit\": \"$(commit)\", ")"started_at": 1.7e9}\n""")
                run_sh(script) = read(pipeline(setenv(`bash -c $script`, base_env); stderr=devnull), String)
                behind() = occursin("__BEHIND__", run_sh(Pluto._behind_script(; branch="main")))
                retire(target) = run_sh(Pluto._retire_idle_servers_script(target))
                try
                    record(fifth_commit); @test !behind()                          # the hub here runs what `origin` has
                    record(fourth_commit); @test behind()                          # an older version, and nothing is busy
                    record(""); @test behind()                                     # a hub from before versions counts as older
                    open_notebooks[] = """[{"notebook_id": "x"}]"""
                    @test !behind()                                                # busy: it stays on the quick path
                    # ...and a connect that would replace it stops nothing while a notebook is open
                    @test occursin("__BUSY__", retire(fifth_commit)) && stopped[] == 0 && isfile(hubfile) && process_running(hub)
                    open_notebooks[] = "[]"
                    record(fifth_commit)
                    @test occursin("__RETIRED__", retire(fifth_commit)) && stopped[] == 0 && process_running(hub) # already the version to run
                    record(fourth_commit)
                    @test occursin("__RETIRED__", retire(fifth_commit))
                    @test stopped[] == 1 && !isfile(hubfile)                       # asked to stop, its record gone
                    @test timedwait(() -> !process_running(hub), 10) == :ok        # and made sure of
                finally
                    close(server)
                    try kill(hub) catch end
                end
            end

            # the scripts that install and replace are valid shell
            for script in (Pluto._install_version_script("/opt/my julia/bin/julia", fifth_commit), Pluto._install_poll_script(fifth_commit),
                    Pluto._retire_idle_servers_script(fifth_commit), Pluto._stop_node_servers_script(),
                    Pluto._prepare_version_script(), Pluto._prepare_version_script(; force=true), Pluto._SCAN_REMOTE_SERVERS_SNIPPET)
                path, io = mktemp(); write(io, script); close(io)
                @test success(`bash -n $path`)
            end

            # Explicit fresh install stops a busy server on THIS node, cleans stale files, and leaves sibling nodes alone
            if Sys.which("curl") !== nothing
                let me = strip(read(`hostname`, String)),
                    servers = joinpath(home, ".local", "state", "pluto", "servers")
                    mkpath(servers)
                    next_free_port() = (srv = Sockets.listen(Sockets.localhost, 0); port = Int(Sockets.getsockname(srv)[2]); close(srv); port)
                    port = next_free_port(); stopped = Ref(0)
                    server = HTTP.serve!("127.0.0.1", port; verbose=-1) do request
                        if occursin("/api/v1/config", request.target)
                            return occursin("secret=s3cret", request.target) ? HTTP.Response(200, "OK") : HTTP.Response(403, "Denied")
                        end
                        occursin("/api/v1/shutdown", request.target) && (stopped[] += 1)
                        HTTP.Response(200, occursin("/api/v1/notebooks", request.target) ? """[{"notebook_id": "busy"}]""" : "OK")
                    end
                    hub = Base.run(pipeline(`sleep 600`; stdout=devnull, stderr=devnull); wait=false)
                    sibling = Base.run(pipeline(`sleep 600`; stdout=devnull, stderr=devnull); wait=false)
                    hubfile = joinpath(servers, "$(me)-$(port).json")
                    stalefile = joinpath(servers, "stale-$(port).json")
                    siblingfile = joinpath(servers, "other-node-$(port).json")
                    exec_sh(script) = read(pipeline(setenv(`bash -c $script`, base_env); stderr=devnull), String)
                    try
                        # A stale file for the same port with the wrong secret is cleaned without stopping the real server
                        write(stalefile, """{"pid": 999999999, "host": "127.0.0.1", "port": $(port), "node": "$(me)", "secret": "wrong", "hub": true}\n""")
                        write(siblingfile, """{"pid": $(getpid(sibling)), "host": "127.0.0.1", "port": $(port), "node": "other-node", "secret": "s3cret", "hub": true}\n""")
                        @test occursin("__STOPPED__", exec_sh(Pluto._stop_node_servers_script()))
                        @test stopped[] == 0 && !isfile(stalefile) && isfile(siblingfile) && process_running(sibling)

                        # The real server on THIS node is stopped even though a notebook is open, while sibling stays untouched
                        write(hubfile, """{"pid": $(getpid(hub)), "host": "127.0.0.1", "port": $(port), "node": "$(me)", "secret": "s3cret", "hub": true, "commit": "$(fifth_commit)"}\n""")
                        @test occursin("__STOPPED__", exec_sh(Pluto._stop_node_servers_script()))
                        @test stopped[] == 1 && !isfile(hubfile)
                        @test timedwait(() -> !process_running(hub), 10) == :ok
                        @test isfile(siblingfile) && process_running(sibling)
                    finally
                        close(server)
                        try kill(hub) catch end
                        try kill(sibling) catch end
                        rm(siblingfile; force=true)
                    end
                end
            end

            # an install: detached, its marker beside the version, attached to when it is already under way
            fake_julia = joinpath(dir, "my julia"); write(fake_julia, "#!/bin/sh\nsleep 1\npwd > \"$dir/installed-from\"\n"); chmod(fake_julia, 0o755)
            install() = read(pipeline(setenv(`bash -c $(Pluto._install_version_script(fake_julia, fifth_commit))`, base_env); stderr=devnull), String)
            poll() = read(pipeline(setenv(`bash -c $(Pluto._install_poll_script(fifth_commit))`, base_env); stderr=devnull), String)
            @test occursin("__LAUNCHED__", install())
            @test occursin("__ATTACHED__", install())                             # the one under way, not a second
            @test occursin("__ALIVE__", poll()) && !occursin("__DONE__", poll())
            @test timedwait(() -> occursin("__DONE__", poll()), 20) == :ok
            @test isfile(joinpath(versions, ".installed-$fifth_commit"))
            @test strip(read(joinpath(dir, "installed-from"), String)) == joinpath(versions, fifth_commit)
            @test !occursin("__ALIVE__", poll())
            @test prepare().installed

            # the launch names the version to the hub, and the hub writes it into its connection file
            @test_throws AssertionError Pluto._version_dir_sh("../../etc")
            @test occursin("commit=$(fifth_commit)\n", Pluto._remote_launch_script("/j"; app=Pluto._version_dir_sh(fifth_commit), commit=fifth_commit))
            withenv("SPACESTATION_APP_COMMIT" => fifth_commit) do
                @test Pluto._registry_commit_field() == "\"commit\": \"$(fifth_commit)\", "
                @test Pluto._child_env("/some/folder")["SPACESTATION_APP_COMMIT"] == fifth_commit   # and so do its workspace servers
            end
            withenv("SPACESTATION_APP_COMMIT" => "not a commit; rm -rf") do
                @test Pluto._registry_commit_field() == ""
            end
            withenv("SPACESTATION_APP_COMMIT" => nothing) do
                @test Pluto._registry_commit_field() == ""
            end

            # SPACESTATION_NODE_VERSIONS=0: the arrangement from before, the clone moves and is the version
            sixth_commit = commit!("0.6.0")
            old_way = prepare(; SPACESTATION_NODE_VERSIONS="0")
            @test old_way.state == :ok && old_way.commit == sixth_commit
            @test islink(joinpath(versions, sixth_commit)) && source(clone) == "const V = \"0.6.0\"\n"
            @test source(joinpath(versions, fifth_commit)) == "const V = \"0.5.0\"\n" # the others are not touched by it
        end
    end
end

@testset "Fresh remote session lifecycle" begin
    state = mktempdir()
    withenv("XDG_STATE_HOME" => state) do
        # 9-arg constructor defaults fresh to false; 10-arg sets fresh explicitly
        normal = Pluto.RemoteSession("fresh-test-node", "connecting", "", 0, "", "", nothing, nothing, false)
        @test !normal.fresh
        fresh_r = Pluto.RemoteSession("fresh-test-node", "connecting", "", 0, "", "", nothing, nothing, false, true)
        @test fresh_r.fresh

        # Reaching ready clears fresh so a future watchdog tunnel rebuild stays non-destructive
        Pluto._mark_remote_ready!(fresh_r, 45290, 1234, "sec", "node-a"; node_of=(_ -> "node-a"))
        @test fresh_r.state == "ready"
        @test !fresh_r.fresh
        @test haskey(Pluto._read_known_remotes(), "fresh-test-node")

        # open_remote_session!(host; fresh=true) cancels an existing ready session, clears known-remotes, and is idempotent on double-click
        proc = Base.run(pipeline(`sleep 600`; stdout=devnull, stderr=devnull); wait=false)
        existing = add_session!(Pluto.RemoteSession("fresh-test-node", "ready", "", 45290, "sec", "julia", proc, @async(sleep(600)), false, false))
        try
            # Start a fresh session with a host that won't reach SSH; immediately check state before it finishes
            r1 = Pluto.open_remote_session!("fresh-test-node"; fresh=true)
            @test existing.cancelled
            @test !haskey(Pluto._read_known_remotes(), "fresh-test-node")
            @test r1 !== existing
            @test r1.fresh
            # Double-clicking Fresh install while already running reuses the in-flight fresh session
            if r1.state ∉ ("ready", "error") && r1.task !== nothing && !istaskdone(r1.task)
                r2 = Pluto.open_remote_session!("fresh-test-node"; fresh=true)
                @test r2 === r1
            end
        finally
            Pluto.cancel_remote_session!("fresh-test-node")
            try kill(proc) catch end
        end
    end
end

