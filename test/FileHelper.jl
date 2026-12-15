using Test
import HTTP
import SpaceStation as Pluto

# A hub hands every read and write of the user's files to a disposable helper process (FileHelper.jl),
# because one file call on a hung filesystem would stop the hub's whole process.
@testset "A hub's file helpers" begin
    state = mktempdir(); ws = mktempdir()
    write(joinpath(ws, "a.jl"), "x = 1\n"); mkdir(joinpath(ws, "sub"))
    withenv("XDG_STATE_HOME" => state, "SPACESTATION_STATE_HOME" => nothing, "SPACESTATION_FILE_HELPER" => "1") do
        Pluto.FILE_HELPER_COUNT[] = 2
        Pluto.FILE_HELPER_START_WAIT[] = 240.0 # a helper's start on a loaded CI machine
        session = Pluto.ServerSession(; options=Pluto.Configuration.from_flat_kwargs(;
            workspace_use_distributed=false, launch_browser=false, hub=true, port_hint=2465,
            require_secret_for_access=false, require_secret_for_open_links=false))
        server = Pluto.run!(session)
        port = session.options.server.port
        base = "http://127.0.0.1:$port"
        get(url; kw...) = HTTP.get(url; retry=false, status_exception=false, cookies=false, connect_timeout=5, readtimeout=30, kw...)
        try
            @test Pluto.file_helpers_active()                                           # decided at start, before any helper is up
            # The page a hub opens asks for the folders before a helper is up. That request waits for
            # the helper: answered 504 "still starting", the launcher said the folders of a healthy
            # machine could not be read, until the page was loaded again.
            @test lock(() -> isempty(Pluto.FILE_HELPERS), Pluto.FILE_HELPERS_LOCK)       # none is up yet: each is a Julia start
            Pluto.FILE_HELPER_DEADLINE[] = 120 # this is about the wait for the start, not about how fast a helper's first answer is on a loaded machine
            early = get("$base/api/v1/browse?path=$(HTTP.escapeuri(ws))"; readtimeout=400)
            Pluto.FILE_HELPER_DEADLINE[] = 3
            early.status == 200 || @info "the early request" early.status String(early.body)
            @test early.status == 200 && occursin("\"sub\"", String(early.body))          # and never served by the hub itself
            @test !lock(() -> isempty(Pluto.FILE_HELPERS), Pluto.FILE_HELPERS_LOCK)
            @test timedwait(() -> lock(() -> length(Pluto.FILE_HELPERS), Pluto.FILE_HELPERS_LOCK) == 2, 240) == :ok
            helpers = lock(() -> copy(Pluto.FILE_HELPERS), Pluto.FILE_HELPERS_LOCK)
            @test all(h -> !process_exited(h.proc), helpers)
            # a helper is nobody's server but its hub's: it does not announce itself
            # (the hub's own kept sign-in is in that directory too; a connection file is a .json)
            @test filter(endswith(".json"), readdir(Pluto.collab_registry_dir())) == [basename(Pluto.collab_registry_path(port))]
            @test Pluto._read_kept_sign_in(Pluto.kept_sign_in_path(port)) == session.secret
            # nobody without its secret gets anything from it, and WITH the secret only the forwarded routes exist
            h1 = helpers[1]
            @test get("http://127.0.0.1:$(h1.port)/api/v1/browse?path=$(HTTP.escapeuri(ws))").status == 403
            @test get("http://127.0.0.1:$(h1.port)/api/v1/local/list?secret=$(h1.secret)").status == 404
            @test get("http://127.0.0.1:$(h1.port)/api/v1/helper/stat?secret=$(h1.secret)&path=$(HTTP.escapeuri(ws))").status == 200
            @test get("$base/api/v1/helper/stat?path=$(HTTP.escapeuri(ws))").status == 404  # the hub has no such route to offer
            # the copy of a connection file for older clients, in the shared home, is written and removed by a helper
            @test Pluto.relay_to_file_helper(HTTP.Request("POST", "/api/v1/helper/private_file?path=" * HTTP.escapeuri(joinpath(ws, "x.json")), Pair{String,String}[], Vector{UInt8}("{}"))).status == 403 # and nothing else
            r = get("$base/api/v1/browse?path=$(HTTP.escapeuri(ws))")
            @test r.status == 200 && occursin("\"sub\"", String(r.body))
            @test get("$base/api/v1/browse?path=/no/such/dir").status == 404          # the helper's answer, relayed as it is
            @test String(get("$base/api/v1/file?path=$(HTTP.escapeuri(joinpath(ws, "a.jl")))").body) == "x = 1\n"
            saved = HTTP.post("$base/api/v1/file/save?path=$(HTTP.escapeuri(joinpath(ws, "b.txt")))", [], "y = 2"; retry=false, status_exception=false, cookies=false)
            @test saved.status == 200 && read(joinpath(ws, "b.txt"), String) == "y = 2"
            # A save can be made conditional on the file still being as the editor read it: the read says
            # when it was written, and a save carrying another time is refused, not written over what
            # somebody else (an agent, a terminal) wrote in between. Through the hub's relay, header and all.
            b_url = "$base/api/v1/file/save?path=$(HTTP.escapeuri(joinpath(ws, "b.txt")))"
            stamp = HTTP.header(get("$base/api/v1/file?path=$(HTTP.escapeuri(joinpath(ws, "b.txt")))"), "X-File-Mtime")
            @test tryparse(Float64, stamp) !== nothing
            sleep(0.05)
            in_time = HTTP.post("$b_url&if_mtime=$(HTTP.escapeuri(stamp))", [], "y = 3"; retry=false, status_exception=false, cookies=false)
            @test in_time.status == 200 && occursin("\"mtime\"", String(in_time.body)) && read(joinpath(ws, "b.txt"), String) == "y = 3"
            too_late = HTTP.post("$b_url&if_mtime=$(HTTP.escapeuri(stamp))", [], "y = 4"; retry=false, status_exception=false, cookies=false)
            @test too_late.status == 409 && read(joinpath(ws, "b.txt"), String) == "y = 3"   # nothing was written
            anyway = HTTP.post(b_url, [], "y = 5"; retry=false, status_exception=false, cookies=false)
            @test anyway.status == 200 && read(joinpath(ws, "b.txt"), String) == "y = 5"      # unconditional, as before
            @test String(get("$base/api/v1/terminals").body) == "{\"terminals\":[]}\n"     # the hub's own, too
            # what a terminal is running is the hub's own answer (it owns the terminals), not a helper's
            running = get("$base/api/v1/terminal/running?tid=no-such-terminal")
            @test running.status == 200 && occursin("\"running\":null", String(running.body))
            # rename and new folder, through the hub's relay: never onto something that exists
            post(path) = HTTP.post("$base$path", [], ""; retry=false, status_exception=false, cookies=false)
            esc(x) = HTTP.escapeuri(joinpath(ws, x))
            @test post("/api/v1/file/mkdir?path=$(esc("made"))").status == 200 && isdir(joinpath(ws, "made"))
            @test post("/api/v1/file/mkdir?path=$(esc("made"))").status == 409
            @test post("/api/v1/file/rename?path=$(esc("b.txt"))&newpath=$(esc("made/c.txt"))").status == 200
            @test !ispath(joinpath(ws, "b.txt")) && read(joinpath(ws, "made", "c.txt"), String) == "y = 5"
            @test post("/api/v1/file/rename?path=$(esc("a.jl"))&newpath=$(esc("made/c.txt"))").status == 409 && isfile(joinpath(ws, "a.jl"))
            @test post("/api/v1/file/rename?path=$(esc("nope"))&newpath=$(esc("x"))").status == 404
            @test post("/api/v1/file/rename?path=$(esc("made"))&newpath=$(esc("renamed"))").status == 200 && isfile(joinpath(ws, "renamed", "c.txt"))
            @test Pluto.hub_isdir(ws) === true && Pluto.hub_isdir(joinpath(ws, "nope")) === false && Pluto.hub_isdir(joinpath(ws, "a.jl")) === false

            # Raw/media/meta file serving through the hub + file helper relay
            pdf_bytes = Vector{UInt8}("%PDF-1.4\n1 0 obj<<>>endobj\n%%EOF\n")
            png_bytes = UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0xff, 0xfe]
            svg_text = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"></svg>"
            html_text = "<!doctype html><html><body><script>1</script></body></html>"
            write(joinpath(ws, "paper.pdf"), pdf_bytes)
            write(joinpath(ws, "plot.png"), png_bytes)
            write(joinpath(ws, "diagram.svg"), svg_text)
            write(joinpath(ws, "report.html"), html_text)
            write(joinpath(ws, "blob.bin"), UInt8[0x00, 0xff, 0xfe, 0x80, 0x81])

            # Default text read refuses binary with 415, as before
            @test get("$base/api/v1/file?path=$(esc("plot.png"))").status == 415
            @test get("$base/api/v1/file?path=$(esc("blob.bin"))").status == 415

            # ?meta=1 returns JSON metadata without reading file bytes
            meta_pdf = get("$base/api/v1/file?path=$(esc("paper.pdf"))&meta=1")
            meta_pdf_body = String(meta_pdf.body)
            @test meta_pdf.status == 200
            @test occursin("application/json", HTTP.header(meta_pdf, "Content-Type"))
            @test occursin("\"mime\":\"application/pdf\"", meta_pdf_body)
            @test occursin("\"inline\":true", meta_pdf_body)
            @test occursin("\"size\":$(length(pdf_bytes))", meta_pdf_body)

            meta_html = get("$base/api/v1/file?path=$(esc("report.html"))&meta=1")
            @test meta_html.status == 200 && occursin("\"inline\":false", String(meta_html.body))

            # ?raw=1 serves allowlisted types inline with nosniff, Accept-Ranges, ETag, and X-File-Size
            raw_pdf = get("$base/api/v1/file?path=$(esc("paper.pdf"))&raw=1")
            @test raw_pdf.status == 200 && raw_pdf.body == pdf_bytes
            @test HTTP.header(raw_pdf, "Content-Type") == "application/pdf"
            @test startswith(HTTP.header(raw_pdf, "Content-Disposition"), "inline;")
            @test HTTP.header(raw_pdf, "X-Content-Type-Options") == "nosniff"
            @test HTTP.header(raw_pdf, "Accept-Ranges") == "bytes"
            @test HTTP.header(raw_pdf, "X-File-Size") == string(length(pdf_bytes))
            etag = HTTP.header(raw_pdf, "ETag")
            @test !isempty(etag)

            # Conditional GET via If-None-Match -> 304 Not Modified
            not_mod = get("$base/api/v1/file?path=$(esc("paper.pdf"))&raw=1"; headers=["If-None-Match" => etag])
            @test not_mod.status == 304 && isempty(not_mod.body)

            # Range request -> 206 Partial Content; unsatisfiable range -> 416
            part = get("$base/api/v1/file?path=$(esc("paper.pdf"))&raw=1"; headers=["Range" => "bytes=0-7"])
            @test part.status == 206 && part.body == pdf_bytes[1:8]
            @test HTTP.header(part, "Content-Range") == "bytes 0-7/$(length(pdf_bytes))"
            suffix = get("$base/api/v1/file?path=$(esc("paper.pdf"))&raw=1"; headers=["Range" => "bytes=-6"])
            @test suffix.status == 206 && suffix.body == pdf_bytes[end-5:end]
            bad_range = get("$base/api/v1/file?path=$(esc("paper.pdf"))&raw=1"; headers=["Range" => "bytes=9999-10000"])
            @test bad_range.status == 416 && HTTP.header(bad_range, "Content-Range") == "bytes */$(length(pdf_bytes))"

            # Inline SVG carries restrictive sandbox CSP
            raw_svg = get("$base/api/v1/file?path=$(esc("diagram.svg"))&raw=1")
            @test raw_svg.status == 200 && HTTP.header(raw_svg, "Content-Type") == "image/svg+xml"
            @test occursin("sandbox", HTTP.header(raw_svg, "Content-Security-Policy"))

            # Non-allowlisted active types (.html) are forced to attachment + octet-stream on ?raw=1
            raw_html = get("$base/api/v1/file?path=$(esc("report.html"))&raw=1")
            @test raw_html.status == 200 && raw_html.body == Vector{UInt8}(html_text)
            @test HTTP.header(raw_html, "Content-Type") == "application/octet-stream"
            @test startswith(HTTP.header(raw_html, "Content-Disposition"), "attachment;")

            # Explicit ?download=1 forces attachment even for inline-allowlisted types
            dl_png = get("$base/api/v1/file?path=$(esc("plot.png"))&download=1")
            @test dl_png.status == 200 && dl_png.body == png_bytes
            @test HTTP.header(dl_png, "Content-Type") == "application/octet-stream"
            @test startswith(HTTP.header(dl_png, "Content-Disposition"), "attachment;")

            # the workspace a forwarded request is about travels in a header only a helper believes
            request = HTTP.Request("GET", "/api/v1/workspace/listing"); request.context[:workspace_root] = ws
            listing = Pluto.relay_to_file_helper(request)
            @test listing.status == 200 && occursin("a.jl", String(listing.body))
            spoofed = get("$base/api/v1/workspace/listing"; headers=[Pluto.WORKSPACE_ROOT_HEADER => HTTP.escapeuri(ws)])
            @test !occursin("a.jl", String(spoofed.body))                               # from a browser it means nothing

            # What hangs is a filesystem, not a helper. A request that gets no answer marks its ROOT as hung,
            # held by the helper that is stuck on it; it is never tried on the other helper (which would stick too)
            other = mktempdir(); mkdir(joinpath(other, "inner"))
            real_ports = [h.port for h in helpers]
            for h in helpers; h.port = 9; end                                            # neither answers
            key = Pluto.filesystem_key(Pluto.tamepath(ws))
            t = time(); busy = get("$base/api/v1/browse?path=$(HTTP.escapeuri(ws))"); took = time() - t
            @test busy.status == 504 && occursin("filesystem_busy", String(busy.body)) && took < 20 # (Windows takes seconds to refuse a closed port)
            # a first miss is a suspicion (a big healthy listing is slow too): the same helper gets one longer try
            suspect = lock(() -> Pluto.SUSPECT_ROOTS[key], Pluto.FILE_HELPERS_LOCK)
            @test lock(() -> isempty(Pluto.HUNG_ROOTS), Pluto.FILE_HELPERS_LOCK)
            @test get("$base/api/v1/browse?path=$(HTTP.escapeuri(ws))").status == 504
            stuck, _, probe_path = lock(() -> Pluto.HUNG_ROOTS[key], Pluto.FILE_HELPERS_LOCK)
            @test stuck === suspect && probe_path == Pluto.tamepath(ws)                   # the same helper, and the very path to ask about
            @test lock(() -> length(Pluto.HUNG_ROOTS) == 1 && isempty(Pluto.SUSPECT_ROOTS), Pluto.FILE_HELPERS_LOCK)
            free = only(h for h in helpers if h !== stuck)
            free.port = real_ports[findfirst(h -> h === free, helpers)]                  # the other helper is fine
            t = time(); again = get("$base/api/v1/browse?path=$(HTTP.escapeuri(ws))"); took = time() - t
            @test again.status == 504 && took < 3                                        # known to be hung: refused at once
            @test get("$base/api/v1/browse?path=$(HTTP.escapeuri(other))").status == 200 # another filesystem is served meanwhile
            @test get("$base/ping").status == 200
            @test Pluto.hub_isdir(ws) === nothing
            # it comes back when the helper that stuck on it can stat that root again
            stuck.port = real_ports[findfirst(h -> h === stuck, helpers)]
            sleep(1.2)
            @test get("$base/api/v1/browse?path=$(HTTP.escapeuri(ws))").status == 200
            @test lock(() -> isempty(Pluto.HUNG_ROOTS), Pluto.FILE_HELPERS_LOCK)

            # a helper that died is replaced: one start at a time, after a pause, however many requests notice
            Pluto.FILE_HELPER_RESPAWN_PAUSE[] = 0.0
            kill(helpers[1].proc); wait(helpers[1].proc)
            statuses = fetch.([@async(get("$base/api/v1/browse?path=$(HTTP.escapeuri(ws))").status) for _ in 1:6])
            @test all(==(200), statuses)
            @test timedwait(() -> lock(() -> length(Pluto.FILE_HELPERS), Pluto.FILE_HELPERS_LOCK) == 2, 240) == :ok
            sleep(1); @test lock(() -> length(Pluto.FILE_HELPERS), Pluto.FILE_HELPERS_LOCK) == 2   # two, not seven

            # with no helper at all the hub still never reads the files itself
            lifelines = lock(() -> copy(Pluto.FILE_HELPERS), Pluto.FILE_HELPERS_LOCK)
            Pluto.FILE_HELPER_RESPAWN_PAUSE[] = 1e9
            foreach(h -> kill(h.proc), lifelines); foreach(h -> wait(h.proc), lifelines)
            none = get("$base/api/v1/browse?path=$(HTTP.escapeuri(ws))")
            @test none.status == 504 && occursin("filesystem_busy", String(none.body))
        finally
            Pluto.FILE_HELPER_RESPAWN_PAUSE[] = 10.0; Pluto.FILE_HELPER_START_WAIT[] = 15.0
            procs = [h.proc for h in lock(() -> copy(Pluto.FILE_HELPERS), Pluto.FILE_HELPERS_LOCK)]
            close(server)
            @test timedwait(() -> all(process_exited, procs), 30) == :ok               # they go with their hub
            @test !Pluto.file_helpers_active()
        end
    end
    # A helper goes when its hub does, and it does not linger. One was found at 100% of a core after
    # its hub had been stopped: its stdin ended and a SIGTERM arrived in the same moment, and the two
    # exits deadlocked. It now leaves without Julia's exit, and a hub never sends SIGTERM behind the close.
    withenv("SPACESTATION_FILE_HELPER" => "1") do
        for ending in (h -> close(h.lifeline.in), h -> Pluto._end_helpers([h]; grace=5.0))
            h = Pluto._spawn_file_helper()
            @test h !== nothing
            h === nothing && continue
            @test !process_exited(h.proc)
            ending(h)
            @test timedwait(() -> process_exited(h.proc), 20) == :ok
            @test h.proc.termsignal == 0                    # it left by itself: nothing had to kill it
        end
    end
    # A hub whose connection files live on the node also announces itself where older clients look (the
    # shared home), and does not write there itself: a helper does, and removes it again at shutdown.
    shared = mktempdir(); node = mktempdir()
    withenv("XDG_STATE_HOME" => shared, "SPACESTATION_STATE_HOME" => node, "SPACESTATION_FILE_HELPER" => "1") do
        Pluto.FILE_HELPER_COUNT[] = 1
        session = Pluto.ServerSession(; options=Pluto.Configuration.from_flat_kwargs(;
            workspace_use_distributed=false, launch_browser=false, hub=true, port_hint=2467,
            require_secret_for_access=false, require_secret_for_open_links=false))
        server = Pluto.run!(session)
        own = Pluto.collab_registry_path(session.options.server.port)
        twin = joinpath(shared, "pluto", "servers", basename(own))
        @test startswith(own, node) && isfile(own)
        @test timedwait(() -> isfile(twin), 240) == :ok                                  # once a helper is up
        @test read(twin, String) == read(own, String)
        Sys.iswindows() || @test filemode(twin) & 0o077 == 0
        close(server)
        @test !isfile(own) && !isfile(twin)
    end
    Pluto.FILE_HELPER_COUNT[] = Sys.islinux() ? 2 : 1
    @testset "hung-ness belongs to a filesystem" begin
        mounts = ["/data/homezvol2/dale", "/dfs6b", "/data", "/tmp", "/"]
        @test Pluto.filesystem_key("/data/homezvol2/dale/dev/a", mounts) == "/data/homezvol2/dale"
        @test Pluto.filesystem_key("/data/homezvol2/dale/dev/b", mounts) == "/data/homezvol2/dale"   # a second folder there costs no helper
        @test Pluto.filesystem_key("/dfs6bother/x", mounts) == "/dfs6bother/x"                       # a prefix is not a parent
        @test Pluto.filesystem_key("/home/me/x", mounts) == "/home/me/x"                             # "/" says nothing
        @test Pluto._unescape_mountinfo("/mnt/with\\040space") == "/mnt/with space"
        request = HTTP.Request("GET", "/api/v1/ssh_hosts")
        @test Pluto._request_path(request) == Pluto.tamepath(homedir())                               # no path named: the home directory, never ""
        withenv("SPACESTATION_USER_HOME" => "/real/home") do
            @test Pluto._request_path(request) == Pluto.tamepath("/real/home")                         # the USER's, when this hub runs from a staged runtime
        end
        request = HTTP.Request("GET", "/api/v1/workspace/listing?path=%2Fa%2Fb"); request.context[:workspace_root] = "/a"
        @test Pluto._request_path(request) == Pluto.tamepath("/a/b")                                  # the most specific path wins
    end
    @testset "raw file range, etag, and disposition helpers" begin
        @test Pluto._parse_byte_range("", Int64(100)) === nothing
        @test Pluto._parse_byte_range("bytes=0-9", Int64(100)) == (Int64(0), Int64(9))
        @test Pluto._parse_byte_range("bytes=90-", Int64(100)) == (Int64(90), Int64(99))
        @test Pluto._parse_byte_range("bytes=-10", Int64(100)) == (Int64(90), Int64(99))
        @test Pluto._parse_byte_range("bytes=0-999999999", Int64(50_000_000)) == (Int64(0), Pluto._RANGE_CHUNK_MAX_BYTES - 1)
        @test Pluto._parse_byte_range("bytes=100-110", Int64(100)) === :invalid
        @test Pluto._parse_byte_range("bytes=10-5", Int64(100)) === :invalid
        @test Pluto._parse_byte_range("bytes=-0", Int64(100)) === :invalid
        @test Pluto._parse_byte_range("items=0-5", Int64(100)) === :invalid
        @test Pluto._parse_byte_range("bytes=0-0", Int64(0)) === :invalid
        @test Pluto._etag_matches("\"10-2000\"", "\"10-2000\"")
        @test Pluto._etag_matches("W/\"10-2000\", \"other\"", "\"10-2000\"")
        @test Pluto._etag_matches("*", "\"10-2000\"")
        @test !Pluto._etag_matches("\"11-2000\"", "\"10-2000\"")
        disp = Pluto._content_disposition("inline", "fig \"2\"\nβ.pdf")
        @test startswith(disp, "inline; filename=\"fig _2___.pdf\"; filename*=UTF-8''")
        @test !occursin('\n', disp) && !occursin('\r', disp)
    end
    withenv("SPACESTATION_FILE_HELPER" => "0") do
        Pluto.start_file_helpers!()
        @test !Pluto.file_helpers_active()                                              # the switch
    end
end
