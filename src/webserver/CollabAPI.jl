###
# The collab HTTP API: how external tools (coding agents, scripts, CI) talk to a LIVE SpaceStation server.
#
# Design constraints (deliberate):
#  - Plain HTTP + the existing Pluto secret for auth (`?secret=...` or cookie) — curl-able from
#    any terminal, no protocol stack, no registration. Works for any tool that can run curl.
#  - Input via query parameters, output as JSON (`format=json`, default) or plain text
#    (`format=text`) — so a thin shell client needs no JSON parser at all.
#  - Server discovery via a connection file (like Jupyter's kernel-*.json): every running server
#    writes `$XDG_STATE_HOME/pluto/servers/<node>-<port>.json` with its port and secret (the <node>
#    prefix keeps servers on a shared $HOME — one per HPC node — from colliding; see collab_registry_path).
#  - Runs are BLOCKING: the HTTP response is held open until the cells finish, so a client gets
#    success/failure from one request. Runs go through the same execution path (and the same
#    execution token) as browser clients — both sides see each other's runs live.
###

# --- a minimal JSON writer (Pluto has no JSON dependency; output only, no parsing needed) ---

function _json_string(s::AbstractString)
    io = IOBuffer()
    print(io, '"')
    for c in s
        if c == '"'
            print(io, "\\\"")
        elseif c == '\\'
            print(io, "\\\\")
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\r'
            print(io, "\\r")
        elseif c == '\t'
            print(io, "\\t")
        elseif UInt32(c) < 0x20
            print(io, "\\u", string(UInt32(c), base=16, pad=4))
        else
            print(io, c)
        end
    end
    print(io, '"')
    String(take!(io))
end

"The inverse of `_json_string` for one string's contents (the text between the quotes)."
function _json_unescape(s::AbstractString)::String
    io = IOBuffer()
    i = firstindex(s)
    while i <= lastindex(s)
        c = s[i]
        if c == '\\' && i < lastindex(s)
            i = nextind(s, i)
            e = s[i]
            if e == 'n'; print(io, '\n')
            elseif e == 'r'; print(io, '\r')
            elseif e == 't'; print(io, '\t')
            elseif e == 'b'; print(io, '\b')
            elseif e == 'f'; print(io, '\f')
            elseif e == 'u' && i + 4 <= lastindex(s)
                code = tryparse(UInt32, s[nextind(s, i):i+4]; base=16)
                if code === nothing
                    print(io, "\\u")
                else
                    print(io, Char(code))
                    i += 4
                end
            else
                print(io, e) # \" \\ \/
            end
        else
            print(io, c)
        end
        i = nextind(s, i)
    end
    String(take!(io))
end

_json(x::AbstractString) = _json_string(x)
_json(x::Bool) = x ? "true" : "false"
_json(x::Integer) = string(x)
_json(x::Real) = isfinite(x) ? string(x) : "null"
_json(::Nothing) = "null"
_json(x::AbstractVector) = "[" * join((_json(v) for v in x), ",") * "]"
_json(x::Vector{<:Pair}) = "{" * join(("$(_json_string(String(first(p)))):$(_json(last(p)))" for p in x), ",") * "}"

# --- server connection registry (Jupyter kernel-<id>.json idiom) ---

# SPACESTATION_STATE_HOME wins over XDG_STATE_HOME: on a cluster the launcher points it at a directory
# on the node's own disk (CollabRemote.jl), because ~/.local/state is on the shared, stalling \$HOME and
# this directory is walked and read by a hub that must never wait on that filesystem (PinCode.jl says
# why one waiting thread is the whole process). Its own variable, so that the terminals a server
# starts — which inherit it, and whose `station` must find these files — do not also move every
# other program's state (shell and editor histories) off \$HOME.
function collab_registry_dir()
    base = get(ENV, "SPACESTATION_STATE_HOME", "")
    isempty(base) && (base = get(ENV, "XDG_STATE_HOME", joinpath(homedir(), ".local", "state")))
    joinpath(base, "pluto", "servers")
end

# Tag the registry filename with the node's hostname: "<node>-<port>.json".
# On a shared $HOME (an HPC cluster mounts the same NFS home on every compute node) this one
# directory is shared by every node's SpaceStation server. A bare "<port>.json" name collides across
# nodes — each node's server independently grabs the same default port (1234), so the second writer
# silently clobbers the first, and discovery/cleanup can't tell whose file is whose. The hostname
# prefix gives each node its own filenames; on a single local machine it's just a constant prefix.
# (Hostnames are filename-safe in practice; sanitize defensively. Readers glob "$(hostname)-*.json"
# on the SAME node, and Julia's gethostname() == the shell's `hostname` — same syscall — so they match.)
_registry_node() = replace(gethostname(), r"[^A-Za-z0-9._-]" => "_")
collab_registry_path(port::Integer) = joinpath(collab_registry_dir(), "$(_registry_node())-$(port).json")

"""
Create/replace a file that is mode 0o600 from the instant it exists — no world-readable window.
Plain `write(path, …)` creates at the umask (typically 0o644) and would need a follow-up chmod to
narrow it, and on a shared \$HOME (the NFS cluster home the node-tagging targets) a co-tenant can
read the secret in that create→chmod race. Passing the mode to the create closes the window: the
file is born 0o600 (umask only clears bits, and 0o600 has none to clear). libuv normalizes the
open flags across platforms; on Windows the mode maps to owner read/write (best effort).
"""
_write_private_file(path::String, contents::AbstractString) = offload_blocking(() -> _write_private_file_now(path, contents))

function _write_private_file_now(path::String, contents::AbstractString)
    # Write a sibling temp file (born 0o600), then rename over the target: readers (discovering
    # CLIs, possibly over NFS on the shared-$HOME clusters this targets) never see a partial or
    # momentarily-absent file, and the rename replaces any stale wider-permission file whole.
    # (Runs off the serving thread — see Offload.jl — because that NFS can also be slow to write.)
    tmp = path * "." * string(rand(UInt32), base=16) * ".tmp"
    flags = Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT | Base.Filesystem.JL_O_TRUNC
    f = Base.Filesystem.open(tmp, flags, 0o600)
    try
        write(f, contents)
        close(f)
        try
            Base.Filesystem.rename(tmp, path)
        catch
            mv(tmp, path; force=true)
        end
    finally
        isopen(f) && close(f)
        isfile(tmp) && try rm(tmp) catch end
    end
    path
end

"""
Where connection files lived before SPACESTATION_STATE_HOME, when that variable has moved them
(`nothing` otherwise). An older client (another laptop, `station` in a plain ssh shell) only
looks there; not finding this server, it would start a second one next to
it. So a server ANNOUNCES itself there as well: once, at start, before it serves anything (a hang
on that filesystem then only delays the start), and never again; later rewrites go to the
node-local file alone. Removed at shutdown, best-effort; a leftover is harmless, readers check the pid.
"""
function legacy_registry_dir()::Union{Nothing,String}
    isempty(get(ENV, "SPACESTATION_STATE_HOME", "")) && return nothing
    legacy = joinpath(get(ENV, "XDG_STATE_HOME", joinpath(user_home(), ".local", "state")), "pluto", "servers")
    legacy == collab_registry_dir() ? nothing : legacy
end

# The installed version this server was started from, when its launcher named one
# (SPACESTATION_APP_COMMIT, CollabRemote.jl "installed versions"). A later connect reads it to know
# whether the server here is the current version; a server that does not say counts as an older one.
function _registry_commit_field()::String
    c = get(ENV, "SPACESTATION_APP_COMMIT", "")
    occursin(r"^[0-9a-f]{7,64}$", c) ? "\"commit\": \"$(c)\", " : ""
end

"Write the connection file that lets external tools discover this live server (port + secret). Flat JSON, greppable with sed — clients need no JSON parser. Mode 0o600: it holds the access secret."
function write_collab_registry_file(session::ServerSession, port::Integer; announce_legacy::Bool=false)
    dir = collab_registry_dir()
    mkpath(dir)
    try
        Sys.iswindows() || chmod(dir, 0o700)  # the registry dir holds secrets; keep it owner-only
    catch
    end
    path = collab_registry_path(port)
    ws = session.options.server.workspace_folder
    _write_private_file(path, """{"pid": $(getpid()), "host": $(_json_string(session.options.server.host)), "port": $(port), "node": $(_json_string(gethostname())), "secret": $(_json_string(session.secret)), "workspace": $(ws === nothing ? "null" : _json_string(tamepath(ws))), "hub": $(session.options.server.hub ? "true" : "false"), $(_registry_commit_field())"spacestation_version": $(_json_string(PLUTO_VERSION_STR)), "pluto_version": $(_json_string(PLUTO_VERSION_STR)), "started_at": $(time())}\n""")
    legacy = announce_legacy ? legacy_registry_dir() : nothing
    if legacy !== nothing
        try
            mkpath(legacy)
            _write_private_file_now(joinpath(legacy, basename(path)), read(path, String))
        catch
        end
    end
    path
end

function remove_collab_registry_file(port::Integer; legacy::Bool=false)
    path = collab_registry_path(port)
    try
        isfile(path) && rm(path)
    catch end
    dir = legacy ? legacy_registry_dir() : nothing
    dir === nothing || try rm(joinpath(dir, basename(path)); force=true) catch end
end

# --- the workspace tree (SpaceStation) ---

"""
Does this file look like a Pluto notebook? (one of the official Pluto file extensions plus the
Pluto header on line 1.)

The extension list is `pluto_file_extensions` — the same one the rest of Pluto uses — so notebooks
saved under the extensions Pluto Desktop recommends (`.plutojl`, `.pluto.jl`, `.nb.jl`, …) show up
in the sidebar as notebooks, not as plain files. The extension only decides whether a file is
*considered*; the header on line 1 is what actually settles it, so an ordinary `.jl` script stays a
file. Reading the first line can fail (permissions, a directory racing us, a binary blob with no
newline) — the sidebar walks whatever is on disk, so failure means "not a notebook", never an error.
"""
function _is_pluto_notebook_file(path::String)::Bool
    endswith_pluto_file_extension(path) || return false
    try
        # The sidebar asks this for every .jl file in every open folder, every poll — on a networked
        # home a single slow open would otherwise stall the serving thread. See Offload.jl.
        offload_blocking(() -> Base.open(io -> startswith(readline(io), _notebook_header), path, "r"))
    catch
        false
    end
end

# Dotfiles ARE shown (you want to see .gitignore, .github/, env files…); we only skip the few
# entries that are pure noise or so large they'd blow the entry budget and bury real files.
const _WORKSPACE_SKIPLIST = (
    "node_modules", "frontend-dist", ".git", ".DS_Store",
    # dependency/build dirs with thousands of entries nobody browses from a notebook workspace
    ".venv", "venv", "__pycache__", ".tox", ".mypy_cache", ".pytest_cache", ".ipynb_checkpoints",
    ".parcel-cache", ".ruff_cache", ".jj",
)

# One entry in the workspace tree, and the listing of a folder: a node is a vector of pairs so it
# serializes as a JSON object, a listing is a vector of those so it serializes as a JSON array.
const _TreeNode = Vector{Pair}
const _TreeListing = Vector{_TreeNode}

# The order names are listed in, everywhere a folder is shown: by letter, not by case. Plain `sort`
# compares code units, which puts every capital before every small letter (`README.md` above
# `fatou.jl`). Names that differ only in case keep a fixed order between them.
_in_name_order(names) = sort(names; by=name -> (lowercase(name), name))

"""
List one folder's own entries as JSON-able pairs — directories first, then files, like every file
browser — without recursing. Each directory node gets an empty `children` listing; the returned
`subdirs` vector pairs those listings with their paths so the caller can fill them in afterwards.
Decrements the shared `budget`; `truncated` says whether this folder had more entries than were left.
"""
function _list_dir_shallow(dir::String, budget::Ref{Int})
    entries = _TreeListing()
    subdirs = Tuple{_TreeListing,String}[]
    names = try
        _in_name_order(readdir(dir))
    catch
        return (entries, subdirs, false)
    end
    truncated = false
    for want_dir in (true, false), name in names
        name ∈ _WORKSPACE_SKIPLIST && continue
        p = joinpath(dir, name)
        isdir(p) == want_dir || continue
        if budget[] <= 0
            truncated = true
            break # both loops: we already know this folder is cut short
        end
        budget[] -= 1
        if want_dir
            children = _TreeListing()
            push!(entries, Pair["name" => name, "path" => p, "type" => "dir", "children" => children])
            push!(subdirs, (children, p))
        else
            push!(entries, Pair[
                "name" => name,
                "path" => p,
                "type" => _is_pluto_notebook_file(p) ? "notebook" : "file",
            ])
        end
    end
    (entries, subdirs, truncated)
end

"""
Is `path` inside `root`, or `root` itself? Both are expected absolute and normalized (`tamepath`).
The workspace listing endpoint answers only for folders under the workspace, so a client bug — or
a hand-written request — cannot walk the rest of the disk through it.

Compared component by component rather than as strings, which is what makes `/ws_other` count as
outside `/ws`. `splitpath` is what knows the platform: on Windows it splits on `\\` as well as `/`
and keeps the drive or UNC share as one component, while on unix a `\\` is an ordinary character in
a filename and stays one. The sidebar's paths are Windows-separated on Windows — `tamepath` is
`abspath`, and every entry's path comes out of `joinpath` — so a check written against `/` alone
would answer "outside the workspace" for every folder below the root there.
"""
function _within(root::String, path::String)
    r, p = splitpath(root), splitpath(path)
    length(p) >= length(r) && view(p, 1:length(r)) == r
end

"""
`path` and its ancestors, root first, each as the name to show and the full path to browse to.

The folder picker cannot build these itself: it would have to know that a Windows path separates
with `\\` and starts with a drive (or a UNC share) rather than a `/`. `splitpath` and `joinpath`
already know, and this is the side of the wire they live on.
"""
function _path_crumbs(path::String)
    parts = splitpath(path)
    [Pair["name" => parts[i], "path" => joinpath(parts[1:i]...)] for i in eachindex(parts)]
end

"""
A folder as somebody typed or pasted it. Explorer's "Copy as path" puts the path in quotes; `D:` is
how a drive is named, and without its separator it means "wherever this process last was on D".
"""
function _typed_path(typed::AbstractString)::String
    s = strip(typed)
    length(s) >= 2 && first(s) == '"' && last(s) == '"' && (s = strip(s[nextind(s, 1):prevind(s, lastindex(s))]))
    Sys.iswindows() && occursin(r"^[A-Za-z]:$", s) && (s = s * "\\")
    tamepath(String(s))
end

"""
One folder, one way to write it. Where names are found whatever their case (Windows, macOS), `c:\\users\\me\\Proj`
and `C:\\Users\\me\\proj` are the same folder, but they were two workspaces: two ids, two servers
running the same notebooks. Each part is written the way its folder lists it, and a trailing separator
goes. Links are left as they are (resolving them would turn a mapped drive into its network path).
"""
function _one_spelling(path::String)::String
    parts = splitpath(path)
    isempty(parts) && return path
    (Sys.iswindows() || Sys.isapple()) || return joinpath(parts...)
    out = occursin(r"^[a-z]:", parts[1]) ? uppercasefirst(parts[1]) : parts[1]
    for part in parts[2:end]
        names = try
            readdir(out)
        catch
            return joinpath(parts...)
        end
        i = something(findfirst(==(part), names), findfirst(n -> lowercase(n) == lowercase(part), names), 0)
        out = joinpath(out, i == 0 ? part : names[i])
    end
    out
end

"The drives of this machine (`C:\\`, `D:\\`), where there are such things. Asked of Windows as a list: no drive is touched, so a network drive that is away costs nothing."
function _drive_roots()::Vector{String}
    Sys.iswindows() || return String[]
    mask = try
        ccall((:GetLogicalDrives, "kernel32"), UInt32, ())
    catch
        UInt32(0)
    end
    [string('A' + i, ":\\") for i in 0:25 if (mask >> i) & 1 == 1]
end

"""
What is wrong with `name` as a file's or folder's name on this system, or `nothing`. On Windows a
colon writes into a hidden stream of another file (`notes 10:30.md` makes an empty `notes 10`), `nul`
and `con` are devices (creating one "works" and there is no file), and a dot or space at the end is
dropped, so the tab that opens points at a file that is not there.
"""
function _name_complaint(name::AbstractString)::Union{Nothing,String}
    Sys.iswindows() || return nothing
    occursin(r"[<>:\"|?*\x00-\x1f]", name) && return "Windows does not take these in a name: < > : \" | ? *"
    (endswith(name, ".") || endswith(name, " ")) && return "a name cannot end in a dot or a space on Windows"
    occursin(r"^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\..*)?$"i, name) && return "$(name) is a name Windows keeps for a device"
    nothing
end

"""
Listing of a workspace folder as JSON-able pairs, depth- and entry-budgeted. Bulky tool directories
(and `.git`) are skipped, but dotfiles are shown.

`depth=0` lists just this folder, which is what the hub's lazy sidebar asks for — one folder per
request, only for folders the user has actually opened. Deeper values pre-walk the tree in one
response; nothing in the hub needs that any more, but `/api/v1/workspace?depth=N` still offers it
for scripts that want the whole shape at once.

The walk is **breadth-first**: every entry of a folder — directories AND files — is listed before
anything descends into a subfolder. A depth-first walk lets one fat subdirectory spend the whole
budget before its siblings, or even its parent's files, are looked at; a workspace containing a
`.venv` then showed two folders in the sidebar and nothing else. Level-by-level, the shallow
entries a person actually wants are the ones that fit in the budget.

A folder the budget stopped short of ends with a `"truncated"` marker entry, so the frontend can
say "not listed" instead of quietly showing a short — or empty — folder.

Once the budget is spent the walk stops immediately: the folders still queued are marked unlisted
without being read at all. This endpoint is polled every 10s by every open hub tab, so an
exhausted budget must cost nothing more, not one `readdir` per folder it declined to list.
"""
# Handlers that only walk the disk and build JSON run off the serving thread as a whole (see
# Offload.jl): the sidebar asks for listings every 10s, and one `readdir` on a networked home that is
# busy with somebody's precompile would otherwise hold the thread that serves the terminal and every
# notebook. These handlers read `session.options` (immutable after startup) and nothing else shared.
#
# In a hub that is not enough (FileHelper.jl): there these handlers do not run at all, the request is
# forwarded to a file-helper process, which runs them and may get stuck doing so.
_offloaded(handler) = (request::HTTP.Request) -> file_helpers_active() ? relay_to_file_helper(request) : offload_blocking(() -> handler(request))

function _workspace_entries(dir::String; depth::Int=6, budget::Ref{Int}=Ref(2000))
    root = _TreeListing()
    isdir(dir) || return root
    mark_unlisted!(into, path) = push!(into, Pair["name" => "…", "path" => path, "type" => "truncated"])
    # the frontier: folders whose contents still have to be listed, as (fill this listing, path, depth left)
    frontier = Tuple{_TreeListing,String,Int}[(root, dir, depth)]
    while !isempty(frontier)
        next_frontier = Tuple{_TreeListing,String,Int}[]
        for (i, (into, path, d)) in enumerate(frontier)
            if budget[] <= 0
                # Nothing left to spend: flag every folder we never opened — the rest of this
                # level, plus everything already queued below it — and stop walking.
                unopened = Iterators.flatten((view(frontier, i:lastindex(frontier)), next_frontier))
                for (rest_into, rest_path, _) in unopened
                    mark_unlisted!(rest_into, rest_path)
                end
                return root
            end
            entries, subdirs, truncated = _list_dir_shallow(path, budget)
            append!(into, entries)
            truncated && mark_unlisted!(into, path)
            d <= 0 && continue
            for (children, child_path) in subdirs
                push!(next_frontier, (children, child_path, d - 1))
            end
        end
        frontier = next_frontier
    end
    root
end

# Walk up from `dir` to the repo's `.git` (a directory, or — for linked worktrees and
# submodules — a file holding "gitdir: <path>"), read its HEAD, and return the current
# branch. Reads the files directly: no `git` subprocess, no dependency on a git binary.
# → ("main", false) on a branch; ("a1b2c3d", true) on a detached HEAD; nothing if not a repo.
function _git_head_info(dir::String)
    git_path = nothing
    d = dir
    while true
        candidate = joinpath(d, ".git")
        if ispath(candidate)
            git_path = candidate
            break
        end
        parent = dirname(d)
        parent == d && break # reached the filesystem root
        d = parent
    end
    git_path === nothing && return nothing

    gitdir = if isdir(git_path)
        git_path
    else
        line = try
            strip(read(git_path, String))
        catch
            return nothing
        end
        startswith(line, "gitdir:") || return nothing
        p = strip(line[(ncodeunits("gitdir:") + 1):end])
        isabspath(p) ? p : normpath(joinpath(dirname(git_path), p))
    end

    head_file = joinpath(gitdir, "HEAD")
    isfile(head_file) || return nothing
    head = try
        strip(read(head_file, String))
    catch
        return nothing
    end
    if startswith(head, "ref:")
        ref = strip(replace(head, r"^ref:\s*" => ""))
        branch = replace(ref, r"^refs/heads/" => "")
        isempty(branch) ? nothing : (branch, false)
    else
        sha = first(head, 7) # detached HEAD: a raw commit sha
        isempty(sha) ? nothing : (sha, true)
    end
end

function _git_workspace_info(dir::String)::Union{Vector{Pair},Nothing}
    info = _git_head_info(dir)
    info === nothing && return nothing
    branch, detached = info
    Pair["branch" => branch, "detached" => detached]
end

# Serialize the API run path per notebook. Two concurrent `run --stale` requests would otherwise
# both snapshot the same stale set before either executes; the loser of the execute-token race then
# re-runs cells that are no longer stale — side effects fire twice and both report success. Holding
# this lock across sync → stale-set computation → run means the second caller computes staleness
# only after the first finished. (Browser runs don't take it — vanilla semantics — and `interrupt`
# stays lock-free so a stuck run can always be cancelled.)
const _API_RUN_LOCKS = Dict{UUID,ReentrantLock}()
const _API_RUN_LOCKS_LOCK = ReentrantLock()
_api_run_lock(notebook::Notebook) = lock(_API_RUN_LOCKS_LOCK) do
    get!(ReentrantLock, _API_RUN_LOCKS, notebook.notebook_id)
end

# --- raw / media / metadata file serving (PDF, images, SVG, video, audio, fonts, downloads) ---
#
# Strict allowlist of MIME types safe to serve inline on the SpaceStation origin with `nosniff`.
# Active web content (.html, .js, .xml, etc.) is deliberately omitted so workspace files can never
# run scripts with SpaceStation's origin cookies; HTML preview uses a sandboxed iframe (`srcdoc`)
# from the text endpoint, and SVG gets a restrictive sandbox CSP header and renders inside `<img>`.
const _INLINE_VIEWER_MIMES = Dict{String,String}(
    ".pdf"   => "application/pdf",
    ".png"   => "image/png",
    ".jpg"   => "image/jpeg",
    ".jpeg"  => "image/jpeg",
    ".gif"   => "image/gif",
    ".webp"  => "image/webp",
    ".avif"  => "image/avif",
    ".bmp"   => "image/bmp",
    ".ico"   => "image/x-icon",
    ".svg"   => "image/svg+xml",
    ".mp4"   => "video/mp4",
    ".m4v"   => "video/mp4",
    ".webm"  => "video/webm",
    ".mov"   => "video/quicktime",
    ".ogv"   => "video/ogg",
    ".mp3"   => "audio/mpeg",
    ".wav"   => "audio/wav",
    ".ogg"   => "audio/ogg",
    ".m4a"   => "audio/mp4",
    ".flac"  => "audio/flac",
    ".aac"   => "audio/aac",
    ".opus"  => "audio/opus",
    ".woff2" => "font/woff2",
    ".woff"  => "font/woff",
    ".ttf"   => "font/ttf",
    ".otf"   => "font/otf",
)

const _TEXT_EDIT_MAX_BYTES = 2_000_000
const _RAW_INLINE_MAX_BYTES = 100_000_000
const _DOWNLOAD_MAX_BYTES = 250_000_000
const _RANGE_CHUNK_MAX_BYTES = 8_000_000

function _content_disposition(kind::AbstractString, filename::AbstractString)::String
    clean = replace(String(filename), r"[\r\n\0]" => "_")
    ascii_name = String(UInt8[(isascii(c) && c != '"' && c != '\\' && c >= ' ') ? UInt8(c) : UInt8('_') for c in clean])
    isempty(ascii_name) && (ascii_name = "file")
    "$(kind); filename=\"$(ascii_name)\"; filename*=UTF-8''$(HTTP.escapeuri(clean))"
end

_file_etag(sz::Integer, mt::Float64)::String = "\"$(sz)-$(round(Int64, mt * 1000))\""

function _etag_matches(header::AbstractString, etag::AbstractString)::Bool
    isempty(header) && return false
    for part in split(header, ',')
        tok = strip(part)
        startswith(tok, "W/") && (tok = SubString(tok, 3))
        (tok == "*" || tok == etag) && return true
    end
    false
end

"""
Parse a single HTTP `Range: bytes=...` header against a file of `total` bytes.
Returns `nothing` when no header is present, `:invalid` when malformed or unsatisfiable (caller
returns 416), or `(start_pos, stop_pos)` as 0-indexed inclusive bounds capped at `_RANGE_CHUNK_MAX_BYTES`.
"""
function _parse_byte_range(header::AbstractString, total::Int64)
    isempty(header) && return nothing
    total <= 0 && return :invalid
    m = match(r"^\s*bytes\s*=\s*(\d*)\s*-\s*(\d*)\s*(?:,.*)?$"i, header)
    m === nothing && return :invalid
    s1, s2 = m.captures[1], m.captures[2]
    if isempty(s1) && isempty(s2)
        return :invalid
    elseif isempty(s1)
        # Suffix range: last N bytes
        suffix = tryparse(Int64, s2)
        (suffix === nothing || suffix <= 0) && return :invalid
        start_pos = max(Int64(0), total - suffix)
        stop_pos = total - 1
    else
        start_pos = tryparse(Int64, s1)
        (start_pos === nothing || start_pos < 0 || start_pos >= total) && return :invalid
        if isempty(s2)
            stop_pos = total - 1
        else
            stop_pos = tryparse(Int64, s2)
            (stop_pos === nothing || stop_pos < start_pos) && return :invalid
            stop_pos = min(stop_pos, total - 1)
        end
    end
    # Cap each chunk so streaming large media over loopback or SSH never spikes memory
    stop_pos = min(stop_pos, start_pos + _RANGE_CHUNK_MAX_BYTES - 1)
    (start_pos, stop_pos)
end

# --- the API routes ---

# A cell that does not run: disabled itself, or downstream of a cell that is. Said in every answer
# about a cell, because nothing else tells it apart from a cell that simply has not run yet (no
# output, no error), and an agent that cannot tell asks for it to be run again and again.
_api_cell_is_off(cell::Cell) = is_disabled(cell) || cell.depends_on_disabled_cells

"The states of a cell as words, for the text answers: `fresh`, or what applies of STALE, COLD, …"
function _api_cell_state(cell::Cell)::String
    flags = String[]
    cell.stale && push!(flags, "STALE")
    cell.workspace_cold && push!(flags, "COLD")
    cell.running && push!(flags, "RUNNING")
    cell.queued && push!(flags, "QUEUED")
    cell.errored && push!(flags, "ERRORED")
    is_disabled(cell) ? push!(flags, "DISABLED") :
    cell.depends_on_disabled_cells && push!(flags, "DISABLED-UPSTREAM")
    isempty(flags) ? "fresh" : join(flags, ",")
end

function _api_cell_pairs(cell::Cell)::Vector{Pair}
    Pair[
        "cell_id" => string(cell.cell_id),
        "code" => cell.code,
        "stale" => cell.stale,
        "workspace_cold" => cell.workspace_cold,
        "disabled" => is_disabled(cell),
        "depends_on_disabled_cells" => cell.depends_on_disabled_cells,
        "queued" => cell.queued,
        "running" => cell.running,
        "errored" => cell.errored,
        "runtime_ns" => cell.runtime === nothing ? nothing : Int64(min(cell.runtime, typemax(Int64) % UInt64)),
        "mime" => string(cell.output.mime),
        "output_text" => _text_representation(cell),
        "output_bytes" => output_bytes(cell),
        "execution_key" => string(cell.execution_key_produced, base=16),
    ]
end

"""
What to say about the weight of a notebook's outputs, or `""` when there is nothing to say. Every
output is sent to a page before it shows the first cell: a notebook whose outputs came to 290 MB
never opened, and nothing said why. Said to the one who can do something about it, with the cells
to look at.
"""
function _api_heavy_outputs_note(notebook::Notebook)::String
    total = output_bytes(notebook.cells)
    total < HEAVY_NOTEBOOK_BYTES && return ""
    heavy = sort!([(output_bytes(c), c) for c in notebook.cells if output_bytes(c) >= HEAVY_OUTPUT_BYTES]; by=first, rev=true)
    named = isempty(heavy) ? "" : " ($(length(heavy)) $(length(heavy) == 1 ? "cell" : "cells") over 1 MB, the largest $(heavy[1][2].cell_id) at $(human_bytes(heavy[1][1])))"
    "outputs: $(human_bytes(total))$(named). A browser downloads all of it before it shows a cell, so the notebook opens slowly, and past a few hundred MB not at all: show a small preview in the cell and keep the full figure in a file (`station guide run`)."
end

"How many lines of a cell's output a digest shows, unless it is asked for another number (`station status --lines`)."
const DIGEST_LINES = 5
"…and how many characters, per line it may show: one line can be a whole page of HTML."
const DIGEST_CHARS_PER_LINE = 200

"""
The start of an output, for a list of cells: its first `lines` lines that are not blank, and how many
more there are. One line was not enough to know what happened: an error often says its name on the
first and what went wrong on the next, and a struct's first line can be its type and nothing else.
"""
function _api_output_digest(text::AbstractString, lines::Integer=DIGEST_LINES)::String
    all_lines = [rstrip(l) for l in eachsplit(text, '\n') if !isempty(strip(l))]
    shown = join(first(all_lines, lines), '\n')
    limit = lines * DIGEST_CHARS_PER_LINE
    length(shown) > limit && (shown = first(shown, limit) * "…")
    more = length(all_lines) - count('\n', shown) - 1
    more > 0 && (shown *= "\n… $(more) more $(more == 1 ? "line" : "lines")")
    shown
end

function _api_cell_text_line(notebook::Notebook, i::Integer, cell::Cell; lines::Integer=DIGEST_LINES, note::String="")::String
    flag_str = _api_cell_state(cell)
    first_line = first(split(cell.code, '\n'; limit=2))
    bytes = output_bytes(cell)
    weight = bytes >= HEAVY_OUTPUT_BYTES ? " [$(human_bytes(bytes))]" : ""
    # the lines after the first stand under it, so that none can be read as the next cell's
    output = replace(_api_output_digest(_text_representation(cell), lines), "\n" => "\n            ")
    "[$i] $(cell.cell_id) $flag_str$note\n    code: $first_line\n    output: $output$weight"
end

function _api_notebook_text(notebook::Notebook, session::ServerSession; lines::Integer=DIGEST_LINES)::String
    n_stale = count(c -> c.stale, notebook.cells)
    n_cold = count(c -> c.workspace_cold, notebook.cells)
    n_off = count(_api_cell_is_off, notebook.cells)
    header = """
    notebook: $(notebook.path)
    notebook_id: $(notebook.notebook_id)
    process: $(notebook.process_status)
    mode: $(is_lazy(session) ? "lazy" : "autorun")
    cells: $(length(notebook.cells)) ($(n_stale) stale, $(n_cold) cold$(n_off == 0 ? "" : ", $(n_off) disabled"))
    """
    heavy = _api_heavy_outputs_note(notebook)
    isempty(heavy) || (header *= heavy * "\n")
    body = join((_api_cell_text_line(notebook, i, c; lines) for (i, c) in enumerate(notebook.cells)), "\n")
    header * "\n" * body * "\n"
end

function _api_notebook_json(notebook::Notebook, session::ServerSession)::String
    _json(Pair[
        "notebook_id" => string(notebook.notebook_id),
        "path" => notebook.path,
        "process_status" => notebook.process_status,
        "mode" => is_lazy(session) ? "lazy" : "autorun",
        "output_bytes" => output_bytes(notebook.cells),
        "cells" => [_api_cell_pairs(c) for c in notebook.cells],
    ])
end

_api_wants_text(query) = get(query, "format", "json") == "text"

_api_error(status, msg, fmt_text) = HTTP.Response(status,
    ["Content-Type" => fmt_text ? "text/plain; charset=utf-8" : "application/json; charset=utf-8"],
    fmt_text ? "error: $msg\n" : _json(Pair["error" => msg]) * "\n")

"Find a notebook by `id` or by `path` (realpath comparison) from query parameters."
function _api_notebook_from_query(session::ServerSession, query)::Union{Notebook,Nothing}
    if haskey(query, "id")
        id = try
            UUID(query["id"])
        catch
            return nothing
        end
        return get(session.notebooks, id, nothing)
    elseif haskey(query, "path")
        requested = try
            realpath(query["path"])
        catch
            return nothing # path does not exist
        end
        for nb in values(session.notebooks)
            if isfile(nb.path) && realpath(nb.path) == requested
                return nb
            end
        end
    end
    nothing
end

# Every workspace's notebooks, as its child reports them (a child that does not answer in time
# counts as busy, which for this purpose means "running"). Loopback requests: async I/O, never a
# blocking call on the serving thread.
function _hub_notebooks_response(as_text::Bool)
    sessions = lock(() -> collect(values(LOCAL_SESSIONS)), LOCAL_SESSIONS_LOCK)
    rows = Pair{String,String}[]
    busy = Ref(false)
    results = Vector{Any}(nothing, length(sessions))
    # all children at once: the cost of this answer is one timeout, not one per stalled child
    @sync for (i, s) in enumerate(sessions)
        @async results[i] = if s.state != "ready"
            :busy # starting, or dead and not yet replaced: not "nothing open"
        else
            try
                HTTP.get("http://127.0.0.1:$(s.port)/api/v1/notebooks?secret=$(HTTP.escapeuri(s.secret))"; connect_timeout=3, readtimeout=5, retry=false, status_exception=false)
            catch
                :busy
            end
        end
    end
    for listing in results
        if listing === :busy || listing === nothing || listing.status != 200
            busy[] = true
            continue
        end
        for m in eachmatch(r"\"notebook_id\":\"([^\"]+)\",\"path\":\"((?:[^\"\\\\]|\\\\.)*)\"", String(listing.body))
            push!(rows, String(m.captures[1]) => _json_unescape(String(m.captures[2])))
        end
    end
    if busy[] && isempty(rows)
        # a child that cannot answer has work of its own; do not read "no answer" as "nothing open".
        # (The sentinel id "busy" is for the yes/no question "is anything running?"; it is not a notebook.)
        push!(rows, "busy" => "(a workspace server is busy)")
    end
    if as_text
        HTTP.Response(200, ["Content-Type" => "text/plain; charset=utf-8"], join(("$(id)\t$(path)" for (id, path) in rows), "\n") * "\n")
    else
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], _json([Pair["notebook_id" => id, "path" => path] for (id, path) in rows]) * "\n")
    end
end

# Ask a workspace's child server to close the notebook at `path`, if it has it open. Best effort:
# the file is being deleted either way. The secret goes to the child in the URL of a loopback
# request, as the proxy does.
function _close_notebook_in_child(s, path::AbstractString)
    try
        listing = HTTP.get("http://127.0.0.1:$(s.port)/api/v1/notebooks?secret=$(HTTP.escapeuri(s.secret))"; connect_timeout=3, readtimeout=10, retry=false, status_exception=false)
        listing.status == 200 || return
        want = tamepath(String(path))
        for m in eachmatch(r"\"notebook_id\":\"([^\"]+)\",\"path\":\"((?:[^\"\\\\]|\\\\.)*)\"", String(listing.body))
            nb_path = _json_unescape(String(m.captures[2]))
            tamepath(nb_path) == want || continue
            HTTP.post("http://127.0.0.1:$(s.port)/shutdown?id=$(m.captures[1])&secret=$(HTTP.escapeuri(s.secret))"; connect_timeout=3, readtimeout=20, retry=false, status_exception=false)
        end
    catch e
        @debug "could not ask the workspace server to close the notebook before deleting it" path exception = e
    end
    nothing
end

"A cell's value drawn as a PNG by the notebook's process, as a response. Never starts a process: a notebook that has none (Safe Preview, a dead worker) is not made to run by looking at it."
function _api_figure_as_png(session::ServerSession, notebook::Notebook, cell::Cell)::HTTP.Response
    not_run = "cell $(cell.cell_id) has not run in this process, which would have to draw the PNG: run it first (`station run … --cell $(cell.cell_id)`)"
    (cell.workspace_cold || !will_run_code(notebook)) && return _api_error(409, not_run, true)
    kind, result = try
        WorkspaceManager.png_in_workspace((session, notebook), cell.cell_id)
    catch e
        return _api_error(500, "the notebook's process could not draw a PNG of cell $(cell.cell_id): $(sprint(showerror, e))", true)
    end
    kind === :png ? HTTP.Response(200, ["Content-Type" => "image/png"], result) :
    kind === :not_run ? _api_error(409, not_run, true) :
    kind === :failed ? _api_error(500, "drawing cell $(cell.cell_id) as a PNG failed: $(result)", true) :
    _api_error(415, "cell $(cell.cell_id) cannot be drawn as a PNG: its value is a $(result), which has no `show` method for image/png", true)
end

function register_collab_api!(router, session::ServerSession)

    function serve_api_notebooks(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        if session.options.server.hub && !haskey(request.context, :workspace_session)
            # A hub has no notebooks of its own; asked at its root, it answers for every workspace it
            # relays. That is what "is anything running here?" means for a hub — the remote update
            # path asks exactly that before retiring a server, and a hub with busy children is busy.
            return _hub_notebooks_response(_api_wants_text(query))
        end
        if _api_wants_text(query)
            body = join(("$(id)\t$(nb.path)" for (id, nb) in session.notebooks), "\n")
            HTTP.Response(200, ["Content-Type" => "text/plain; charset=utf-8"], body * "\n")
        else
            body = _json([Pair["notebook_id" => string(id), "path" => nb.path] for (id, nb) in session.notebooks])
            HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], body * "\n")
        end
    end
    HTTP.register!(router, "GET", "/api/v1/notebooks", serve_api_notebooks)

    function serve_api_notebook(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        fmt_text = _api_wants_text(query)
        notebook = _api_notebook_from_query(session, query)
        notebook === nothing && return _api_error(404, "notebook not found — is it open in this server? (pass ?path=/abs/path.jl or ?id=<uuid>)", fmt_text)
        # how much of each output the text shows; the JSON has all of it
        lines = something(tryparse(Int, get(query, "lines", string(DIGEST_LINES))), 0)
        1 <= lines <= 9999 || return _api_error(400, "lines must be a number from 1 to 9999", fmt_text)
        # Sync from disk BEFORE reporting, so `status` reflects the current file — not whatever the
        # in-memory notebook was before the background watcher's ~0.4s debounce caught up. This makes
        # the agent flow deterministic: edit the .jl, then `status` immediately shows the right cells
        # STALE. save=false keeps it read-only (no .jl rewrite); in lazy mode a sync only marks stale,
        # never runs — the two-tier "edit stages, run applies" contract is preserved exactly.
        # allow_destructive=false: cell REMOVALS are left to the watcher/run syncs — on this
        # undebounced read they may be an artifact of catching the file mid-write, and applying
        # them escalates to a variable-deleting run that saves. Status must stay read-only.
        if !isempty(notebook.path) && isfile(notebook.path)
            try
                synced_update_from_file(session, notebook; save=false, run_async=false, allow_destructive=false)
            catch e
                @warn "notebook status: syncing from file before reporting failed" exception = (e, catch_backtrace())
            end
        end
        if fmt_text
            HTTP.Response(200, ["Content-Type" => "text/plain; charset=utf-8"], _api_notebook_text(notebook, session; lines))
        else
            HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], _api_notebook_json(notebook, session) * "\n")
        end
    end
    HTTP.register!(router, "GET", "/api/v1/notebook", serve_api_notebook)

    # A notebook's package environment, for the hub's "open in a terminal" action (issue #29):
    # whether Pluto manages one, where it is, and the exact command that activates it in a shell
    # (composed here so the client never has to know which Julia or which shell is in play).
    function serve_api_notebook_env(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        notebook = _api_notebook_from_query(session, query)
        notebook === nothing && return _api_error(404, "notebook not found — is it open in this server? (pass ?path=/abs/path.jl or ?id=<uuid>)", false)
        env_dir = notebook_env_dir(notebook; session)
        command = env_dir === nothing ? nothing : notebook_env_command(notebook; session)
        running = try
            WorkspaceManager.get_workspace((session, notebook); allow_creation=false) !== nothing
        catch
            false
        end
        body = _json(Pair[
            "managed" => notebook.nbpkg_ctx !== nothing && command !== nothing, # Pluto keeps it; else the notebook activated a project itself
            "env_dir" => env_dir,
            "command" => command,
            "running" => running,
        ])
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], body * "\n")
    end
    HTTP.register!(router, "GET", "/api/v1/notebook/env", serve_api_notebook_env)

    # Read ONE cell's FULL output (the status digest caps each cell at 20k; this returns up to 200k
    # so an agent can pull a long result it saw truncated in `status`).
    function serve_api_cell(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        fmt_text = _api_wants_text(query)
        notebook = _api_notebook_from_query(session, query)
        notebook === nothing && return _api_error(404, "notebook not found — is it open in this server? (pass ?path=/abs/path.jl or ?id=<uuid>)", fmt_text)
        haskey(query, "cell") || return _api_error(400, "specify ?cell=<uuid>", fmt_text)
        cid = try
            UUID(strip(query["cell"]))
        catch
            return _api_error(400, "invalid cell id: $(query["cell"])", fmt_text)
        end
        haskey(notebook.cells_dict, cid) || return _api_error(404, "no cell with id $(query["cell"])", fmt_text)
        cell = notebook.cells_dict[cid]
        full = _text_representation(cell; limit=200_000)
        if fmt_text
            state = _api_cell_state(cell)
            body = "cell: $(cell.cell_id)\nstate: $(state)\nmime: $(cell.output.mime)\n\ncode:\n$(cell.code)\n\noutput:\n$(full)\n"
            HTTP.Response(200, ["Content-Type" => "text/plain; charset=utf-8"], body)
        else
            body = _json(Pair[
                "cell_id" => string(cell.cell_id),
                "code" => cell.code,
                "stale" => cell.stale, "workspace_cold" => cell.workspace_cold,
                "disabled" => is_disabled(cell), "depends_on_disabled_cells" => cell.depends_on_disabled_cells,
                "queued" => cell.queued, "running" => cell.running, "errored" => cell.errored,
                "mime" => string(cell.output.mime),
                "output_text" => full,
            ])
            HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], body * "\n")
        end
    end
    HTTP.register!(router, "GET", "/api/v1/notebook/cell", serve_api_cell)

    # Read ONE cell's rendered figure as raw image bytes — opt-in (separate request), so figures
    # never bloat `status`. Only when the cell's output mime is image/* (png/svg/jpeg/…).
    # `?as=png` asks for a PNG whatever the cell shows: many who can look at an image cannot look at
    # an SVG, which is what Plots.jl shows itself as. The notebook's process then draws it anew.
    function serve_api_figure(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        notebook = _api_notebook_from_query(session, query)
        notebook === nothing && return _api_error(404, "notebook not found — is it open? (pass ?path= or ?id=)", true)
        haskey(query, "cell") || return _api_error(400, "specify ?cell=<uuid>", true)
        cid = try
            UUID(strip(query["cell"]))
        catch
            return _api_error(400, "invalid cell id: $(query["cell"])", true)
        end
        haskey(notebook.cells_dict, cid) || return _api_error(404, "no cell with id $(query["cell"])", true)
        cell = notebook.cells_dict[cid]
        mime = string(cell.output.mime)
        if get(query, "as", "shown") == "png" && mime != "image/png"
            return _api_figure_as_png(session, notebook, cell)
        end
        startswith(mime, "image/") || return _api_error(415, "cell $(cell.cell_id) output is $(mime), not an image — use `status`/the cell endpoint for text & rich results (or `--png`, when its value can be drawn as one)", true)
        body = cell.output.body
        bytes = body isa Vector{UInt8} ? body :
                body isa String ? Vector{UInt8}(codeunits(body)) :
                return _api_error(404, "cell $(cell.cell_id) has no image bytes", true)
        HTTP.Response(200, ["Content-Type" => mime], bytes)
    end
    HTTP.register!(router, "GET", "/api/v1/notebook/figure", serve_api_figure)

    function serve_api_run(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        fmt_text = _api_wants_text(query)
        notebook = _api_notebook_from_query(session, query)
        notebook === nothing && return _api_error(404, "notebook not found — is it open in this server? (pass ?path=/abs/path.jl or ?id=<uuid>)", fmt_text)
        lock(_api_run_lock(notebook)) do

        # Sync from disk BEFORE deciding what is stale and running. The documented agent workflow is
        # "edit the .jl, then `station run --stale`" — but the background file watcher only syncs
        # after a ~0.4s debounce (SessionActions.jl), so an edit-then-immediately-run races it: we
        # would run the OLD in-memory cells and, because the run also saves, write them straight back
        # over the just-written file — silently losing the edit and returning success. Loading here
        # picks up the current file and marks the right cells stale (lazy) deterministically,
        # regardless of watcher timing. It is a no-op when already in sync, and idempotent with a
        # concurrent watcher load (which then sees no diff). Skipped when the file was never saved.
        if !isempty(notebook.path) && isfile(notebook.path)
            synced = try
                synced_update_from_file(session, notebook; run_async=false)
            catch e
                @warn "notebook/run: syncing the notebook from its file before running failed" exception = (e, catch_backtrace())
                false
            end
            if !synced
                # Never continue with the old in-memory notebook: the run path saves, so doing so
                # could overwrite the agent's newer (temporarily incomplete or invalid) file.
                return _api_error(409,
                    "cannot run because the notebook file could not be parsed completely; no code was run and the file was not changed. Finish the write, verify the Pluto cell markers/order block, then retry `status` and `run`.",
                    fmt_text)
            end
        end

        cells = if get(query, "stale", "") == "true"
            filter(c -> c.stale, notebook.cells)
        elseif haskey(query, "cells")
            ids = split(query["cells"], ',')
            resolved = Cell[]
            for id_str in ids
                id = try
                    UUID(strip(id_str))
                catch
                    return _api_error(400, "invalid cell id: $id_str", fmt_text)
                end
                haskey(notebook.cells_dict, id) || return _api_error(404, "no cell with id $id_str", fmt_text)
                push!(resolved, notebook.cells_dict[id])
            end
            resolved
        else
            return _api_error(400, "specify ?stale=true or ?cells=<id>,<id>,…", fmt_text)
        end

        requested_ids = Set(cell_id.(cells))
        if is_lazy(session)
            cells = expand_stale_ancestors(notebook, cells)
        end

        # Honesty check. When code execution is off — Safe Preview (waiting_for_permission: how the
        # workspace hub opens notebooks until a human clicks "Run notebook code") or a dead worker
        # (no_process) — update_save_run! silently skips execution, and this endpoint used to count
        # 0 errored cells and report "RESULT: ok (N cells ran)", exit 0. An unattended agent must
        # get a hard failure it can act on instead.
        if !isempty(cells) && !will_run_code(notebook)
            hint = notebook.process_status == ProcessStatus.waiting_for_permission ?
                "the notebook is in Safe Preview — a human must grant execution in the browser (\"Run notebook code\"), or the notebook must be opened with execution allowed" :
                "the worker process is not running — recover it with `restart`"
            return _api_error(409, "cannot run: code execution is disabled for this notebook (process: $(notebook.process_status)); $hint", fmt_text)
        end

        if !isempty(cells)
            # blocking: the same path as a browser run request, behind the same execution token
            update_save_run!(session, notebook, cells; run_async=false, save=true, auto_solve_multiple_defs=true)
        end

        # A cell that was asked for and is switched off did not run, and is not counted as if it had:
        # "ok (62 cells ran)" for 62 disabled cells is how an agent comes to run them over and over.
        n_off = count(_api_cell_is_off, cells)
        n_ran = length(cells) - n_off
        n_errored = count(c -> c.errored, cells)
        headers = [
            "Content-Type" => fmt_text ? "text/plain; charset=utf-8" : "application/json; charset=utf-8",
            "X-SpaceStation-Cells-Ran" => string(n_ran),
            "X-SpaceStation-Cells-Errored" => string(n_errored),
            "X-SpaceStation-Cells-Disabled" => string(n_off),
            # Pre-release aliases, for a client older than this server.
            "X-Pluto-Cells-Ran" => string(n_ran),
            "X-Pluto-Cells-Errored" => string(n_errored),
        ]
        if fmt_text
            lines = String[]
            for (i, c) in enumerate(cells)
                push!(lines, _api_cell_text_line(notebook, i, c; note=(cell_id(c) ∈ requested_ids ? "" : " (pulled in)")))
            end
            off_note = n_off == 0 ? "" : "; $(n_off) disabled, not run: a cell runs again once `disabled = true` is taken off it, or off the cell it depends on"
            heavy = _api_heavy_outputs_note(notebook)
            isempty(heavy) || push!(lines, "NOTE: " * heavy)
            push!(lines, (n_errored == 0 ? "RESULT: ok ($(n_ran) cells ran)" : "RESULT: errored ($(n_errored) of $(n_ran) cells errored)") * off_note)
            HTTP.Response(200, headers, join(lines, "\n") * "\n")
        else
            body = _json(Pair[
                "ok" => n_errored == 0,
                "cells_ran" => n_ran,
                "cells_errored" => n_errored,
                "cells_disabled" => n_off,
                "output_bytes" => output_bytes(notebook.cells),
                "cells" => [vcat(_api_cell_pairs(c), Pair["pulled_in" => cell_id(c) ∉ requested_ids]) for c in cells],
            ])
            HTTP.Response(200, headers, body * "\n")
        end

        end # lock(_api_run_lock(notebook))
    end
    HTTP.register!(router, "POST", "/api/v1/notebook/run", serve_api_run)

    function serve_api_browse(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        path = haskey(query, "path") ? _typed_path(query["path"]) : homedir()
        isdir(path) || return _api_error(404, "not a directory: $path", false)
        path = _one_spelling(path)
        dirs = String[]
        try
            for name in _in_name_order(readdir(path))
                startswith(name, ".") && continue
                isdir(joinpath(path, name)) && push!(dirs, name)
            end
        catch end
        # Folders and breadcrumbs both arrive with their paths already joined, so the browser never
        # has to guess a separator to build one.
        body = _json(Pair[
            "path" => path,
            "parent" => dirname(path),
            "entries" => [Pair["name" => name, "path" => joinpath(path, name)] for name in dirs],
            "crumbs" => _path_crumbs(path),
            "drives" => _drive_roots(),
        ])
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], body * "\n")
    end
    HTTP.register!(router, "GET", "/api/v1/browse", _offloaded(serve_api_browse))
    HTTP.register!(router, "GET", "/api/v1/helper/stat", serve_helper_stat) # these answer in a file helper only (FileHelper.jl)
    HTTP.register!(router, "POST", "/api/v1/helper/private_file", serve_helper_private_file)
    HTTP.register!(router, "DELETE", "/api/v1/helper/private_file", serve_helper_private_file)

    function serve_api_workspace_open(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        haskey(query, "path") || return _api_error(400, "pass ?path=/abs/folder", false)
        path = tamepath(query["path"])
        isdir(path) || return _api_error(400, "not a directory: $path", false)
        session.options.server.workspace_folder = path
        # refresh the connection file so external tools see the new workspace root
        port = session.options.server.port
        port isa Integer && try
            write_collab_registry_file(session, port)
        catch end
        # seed the newly-opened workspace's AGENTS.md/CLAUDE.md collab section (on by default;
        # SPACESTATION_AGENTS_MD=0 / --no-agents-md opts out)
        try
            maybe_write_agents_md(session)
        catch end
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], _json(Pair["ok" => true, "root" => path]) * "\n")
    end
    HTTP.register!(router, "POST", "/api/v1/workspace/open", leaf_only(session, serve_api_workspace_open))

    # Clear the workspace (back to the launcher) — the "home" button on a tunneled server switches
    # workspaces in-place rather than opening new tabs, so it needs a way to return to the homebase.
    function serve_api_workspace_close(request::HTTP.Request)
        session.options.server.workspace_folder = nothing
        port = session.options.server.port
        port isa Integer && try
            write_collab_registry_file(session, port)
        catch end
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], _json(Pair["ok" => true]) * "\n")
    end
    HTTP.register!(router, "POST", "/api/v1/workspace/close", serve_api_workspace_close)

    # Capabilities the frontend needs even before a workspace exists. `tunneled` = this server is reached
    # over an SSH tunnel (set at remote launch): its child workspace ports aren't forwarded to the browser,
    # so the launcher opens workspaces IN-PLACE instead of spawning unreachable child tabs.
    function serve_api_config(request::HTTP.Request)
        body = _json(Pair[
            "tunneled" => haskey(ENV, "SPACESTATION_TUNNELED") || haskey(ENV, "PLUTOSPACE_TUNNELED"),
            "pluto_version" => PLUTO_VERSION_STR,
            # A hub never runs notebooks itself: this page's workspace (if any) is relayed to a child
            # server under /w/<id>/ (see Proxy.jl). `wid` names it.
            "hub" => session.options.server.hub,
            "wid" => get(request.context, :workspace_id, nothing),
            # A workspace on another machine, shown by this hub at /h/<host>/w/<id>/ (RemoteHosts.jl):
            # which host, and the separate origin (with its unguessable path) its notebooks load from.
            "host" => get(request.context, :remote_host, nothing),
            "content_base" => get(request.context, :content_base, nothing),
            # the integrated terminal's pty is ConPTY here — xterm.js needs to know to enable
            # its Windows heuristics (see TerminalView in land.js)
            "windows" => Sys.iswindows(),
            # The extensions that make a new file a notebook. The hub has to answer this for a name
            # the user is still typing — no file exists yet, so it cannot ask about `type` the way
            # the sidebar does — and serving the list lets it answer with THIS server's list rather
            # than whatever its bundle shipped with. `frontend/common/PlutoFileExtensions.js` is the
            # fallback for when this request fails; a test pins it to the list above.
            "notebook_extensions" => pluto_file_extensions,
        ])
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], body * "\n")
    end
    HTTP.register!(router, "GET", "/api/v1/config", serve_api_config)

    function serve_api_ssh_hosts(request::HTTP.Request)
        # the user's already-keyed remotes: Host entries from ~/.ssh/config (wildcards skipped)
        hosts = String[]
        config = joinpath(homedir(), ".ssh", "config")
        if isfile(config)
            for line in eachline(config)
                m = match(r"^\s*Host\s+(.+)$"i, line)
                m === nothing && continue
                for h in split(m.captures[1])
                    (occursin('*', h) || occursin('?', h) || occursin('!', h)) && continue
                    push!(hosts, String(h))
                end
            end
        end
        body = _json(unique(hosts))
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], body * "\n")
    end
    HTTP.register!(router, "GET", "/api/v1/ssh_hosts", _offloaded(serve_api_ssh_hosts))

    # The workspace root: its own entries, plus the git branch the sidebar header shows. `?depth=N`
    # (default 0, this folder only) pre-walks N levels into the response for a caller that wants the
    # whole shape in one go — the hub does not, it expands folders one at a time via /listing below.
    # Under a hub's `/w/<id>/` the folder is the request's workspace (Proxy.jl records it in the
    # context); at the root it is the server's own.
    function _workspace_root(request::HTTP.Request)
        if is_file_helper_process() # the hub names the workspace a forwarded request is about
            root = HTTP.header(request, WORKSPACE_ROOT_HEADER, "")
            isempty(root) || return HTTP.unescapeuri(root)
        end
        get(request.context, :workspace_root, session.options.server.workspace_folder)
    end

    function serve_api_workspace(request::HTTP.Request)
        ws = _workspace_root(request)
        ws === nothing && return _api_error(404, "this server has no workspace folder — start with SpaceStation.run(\"/path\")", false)
        root = tamepath(ws)
        isdir(root) || return _api_error(404, "workspace folder does not exist: $root", false)
        query = HTTP.queryparams(HTTP.URI(request.target))
        depth = if haskey(query, "depth")
            d = tryparse(Int, query["depth"])
            d === nothing && return _api_error(400, "depth must be an integer, got $(query["depth"])", false)
            max(0, d)
        else
            0
        end
        body = _json(Pair[
            "root" => root,
            "entries" => _workspace_entries(root; depth),
            "git" => _git_workspace_info(root),
        ])
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], body * "\n")
    end
    # A server with no workspace (a hub's own page, the launcher) says so itself, at once. Asked of a
    # file helper it is the same answer later, and while the helpers are still starting it was "busy":
    # for the first seconds after every cold start the launcher drew a workspace's sidebar under "the
    # disk these files are on is not answering".
    serve_api_workspace_here = _offloaded(serve_api_workspace)
    HTTP.register!(router, "GET", "/api/v1/workspace", request -> _workspace_root(request) === nothing ? serve_api_workspace(request) : serve_api_workspace_here(request))

    # One folder's entries, nothing below it. This is what makes the sidebar's cost track what the
    # user has open rather than the size of the workspace: the hub asks for a folder when it is
    # expanded, and its 10s poll re-asks only for the folders currently on screen. The recursive
    # walk could not do that — it re-read (and re-serialized) the entire tree six times a minute,
    # and needed an entry budget to stay bounded, which is what used to hide files.
    function serve_api_workspace_listing(request::HTTP.Request)
        ws = _workspace_root(request)
        ws === nothing && return _api_error(404, "this server has no workspace folder — start with SpaceStation.run(\"/path\")", false)
        root = tamepath(ws)
        query = HTTP.queryparams(HTTP.URI(request.target))
        path = haskey(query, "path") ? tamepath(query["path"]) : root
        _within(root, path) || return _api_error(403, "path is outside the workspace: $path", false)
        isdir(path) || return _api_error(404, "not a directory: $path", false)
        body = _json(Pair["path" => path, "entries" => _workspace_entries(path; depth=0)])
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], body * "\n")
    end
    HTTP.register!(router, "GET", "/api/v1/workspace/listing", _offloaded(serve_api_workspace_listing))

    function serve_api_file_get(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        haskey(query, "path") || return _api_error(400, "pass ?path=/abs/file", false)
        path = tamepath(query["path"])
        st = try
            offload_blocking(() -> stat(path))
        catch
            nothing
        end
        (st !== nothing && isfile(st)) || return _api_error(404, "not a file: $path", false)
        sz = Int64(st.size)
        mt = Float64(st.mtime)
        ext = lowercase(splitext(path)[2])
        inline_mime = get(_INLINE_VIEWER_MIMES, ext, nothing)

        # Fast metadata-only probe (single stat, zero file bytes read) for viewers and binary cards
        if get(query, "meta", "") == "1"
            reported_mime = something(inline_mime, MIMEs.contenttype_from_mime(MIMEs.mime_from_path(path, MIME"application/octet-stream"())))
            body = _json(Pair[
                "path" => path,
                "name" => basename(path),
                "size" => sz,
                "mtime" => mt,
                "mime" => reported_mime,
                "inline" => inline_mime !== nothing,
            ])
            return HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8", "Cache-Control" => "no-cache"], body * "\n")
        end

        # Raw inline media/document serving (?raw=1) or explicit file download (?download=1)
        if get(query, "raw", "") == "1" || get(query, "download", "") == "1"
            as_download = get(query, "download", "") == "1" || inline_mime === nothing
            ctype = as_download ? "application/octet-stream" : inline_mime
            etag = _file_etag(sz, mt)
            headers = Pair{String,String}[
                "Content-Type" => ctype,
                "Content-Disposition" => _content_disposition(as_download ? "attachment" : "inline", basename(path)),
                "X-Content-Type-Options" => "nosniff",
                "Accept-Ranges" => "bytes",
                "Cache-Control" => "no-cache",
                "ETag" => etag,
                "X-File-Mtime" => string(mt),
                "X-File-Size" => string(sz),
            ]
            if !as_download && inline_mime == "image/svg+xml"
                push!(headers, "Content-Security-Policy" => "default-src 'none'; img-src 'self' data:; style-src 'unsafe-inline'; sandbox")
            end

            range_hdr = HTTP.header(request, "Range", "")
            if !isempty(range_hdr)
                parsed = _parse_byte_range(range_hdr, sz)
                parsed === :invalid && return HTTP.Response(416, ["Content-Range" => "bytes */$sz", "Accept-Ranges" => "bytes"], "")
                start_pos, stop_pos = parsed
                len = Int(stop_pos - start_pos + 1)
                bytes = try
                    offload_blocking() do
                        open(path, "r") do io
                            seek(io, start_pos)
                            read(io, len)
                        end
                    end
                catch
                    return _api_error(500, "could not read file", false)
                end
                isempty(bytes) && return HTTP.Response(416, ["Content-Range" => "bytes */$sz", "Accept-Ranges" => "bytes"], "")
                actual_stop = start_pos + length(bytes) - 1
                push!(headers, "Content-Range" => "bytes $(start_pos)-$(actual_stop)/$(sz)")
                return HTTP.Response(206, headers, bytes)
            end

            if _etag_matches(HTTP.header(request, "If-None-Match", ""), etag)
                return HTTP.Response(304, headers, UInt8[])
            end

            limit = as_download ? _DOWNLOAD_MAX_BYTES : _RAW_INLINE_MAX_BYTES
            if sz > limit
                mb = round(Int, limit / 1_000_000)
                return _api_error(413, "file too large to load directly (> $(mb) MB)", false)
            end

            bytes = try
                offload_blocking(() -> read(path))
            catch
                return _api_error(500, "could not read file", false)
            end
            return HTTP.Response(200, headers, bytes)
        end

        sz > _TEXT_EDIT_MAX_BYTES && return _api_error(413, "file too large to edit here (> 2 MB)", false)
        content = try
            offload_blocking(() -> read(path, String))
        catch
            return _api_error(500, "could not read file", false)
        end
        isvalid(content) || return _api_error(415, "not a UTF-8 text file", false)
        # when it was last written, for a save that must not overwrite what somebody else wrote since
        HTTP.Response(200, ["Content-Type" => "text/plain; charset=utf-8", "X-File-Mtime" => string(mt), "X-File-Size" => string(sz)], content)
    end
    HTTP.register!(router, "GET", "/api/v1/file", _offloaded(serve_api_file_get))

    function serve_api_file_save(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        haskey(query, "path") || return _api_error(400, "pass ?path=/abs/file", false)
        path = tamepath(query["path"])
        isdir(dirname(path)) || return _api_error(400, "no such directory: $(dirname(path))", false)
        # `if_mtime`: save only if the file is still as the editor read it. Here files are edited by
        # people and by agents at once; without this, Save put an old copy over a newer one, silently.
        expected = tryparse(Float64, get(query, "if_mtime", ""))
        if expected !== nothing && isfile(path) && mtime(path) != expected
            return _api_error(409, "the file changed on disk since it was opened", false)
        end
        # atomic, like the notebook save path; unique tmp so concurrent saves of the same
        # path can't interleave writes into one temp file
        tmp = path * ".spacestation_tmp." * string(rand(UInt32), base=16)
        try
            write(tmp, request.body)
            # `rename` puts the new file in the old one's place in one step. (`mv(force=true)` removes
            # the old one first on older Julia: a moment with no file, and on Windows, where a file
            # another program has open cannot be replaced, the removal could succeed and the move fail.)
            # A scanner or an indexer holds a file for an instant on Windows: try again before giving up.
            for attempt in 1:(Sys.iswindows() ? 5 : 1)
                try
                    Base.Filesystem.rename(tmp, path)
                    break
                catch
                    attempt == (Sys.iswindows() ? 5 : 1) && rethrow()
                    sleep(0.1 * attempt)
                end
            end
        catch e
            rm(tmp; force=true) # or it stays in the tree as `name.spacestation_tmp.1a2b`
            return _api_error(500, "could not save: $(sprint(showerror, e))", false)
        end
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], """{"ok": true, "mtime": $(mtime(path))}\n""")
    end
    HTTP.register!(router, "POST", "/api/v1/file/save", _offloaded(serve_api_file_save))

    function serve_api_file_new(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        haskey(query, "path") || return _api_error(400, "pass ?path=/abs/file", false)
        path = tamepath(query["path"])
        isfile(path) && return _api_error(409, "file already exists: $path", false)
        isdir(dirname(path)) || return _api_error(400, "no such directory: $(dirname(path))", false)
        complaint = _name_complaint(basename(path))
        complaint === nothing || return _api_error(400, complaint, false)
        try
            write(path, "")
        catch e
            return _api_error(500, "could not create: $(sprint(showerror, e))", false)
        end
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], """{"ok": true}\n""")
    end
    HTTP.register!(router, "POST", "/api/v1/file/new", _offloaded(serve_api_file_new))

    # Rename or move a file or a folder. Never onto something that exists. A notebook's output cache
    # goes with it. (A notebook that is RUNNING is moved with `/move?id=…`, which also tells its session.)
    function serve_api_file_rename(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        (haskey(query, "path") && haskey(query, "newpath")) || return _api_error(400, "pass ?path=/abs/old&newpath=/abs/new", false)
        path = tamepath(query["path"]); newpath = tamepath(query["newpath"])
        ispath(path) || return _api_error(404, "no such file or folder: $path", false)
        # `foo.jl` to `Foo.jl`: where case is not told apart the new name "exists", and it is this file
        only_case = ispath(newpath) && path != newpath && lowercase(path) == lowercase(newpath) && try
            Base.Filesystem.samefile(path, newpath)
        catch
            false
        end
        ispath(newpath) && !only_case && return _api_error(409, "$(basename(newpath)) already exists", false)
        isdir(dirname(newpath)) || return _api_error(400, "no such directory: $(dirname(newpath))", false)
        complaint = _name_complaint(basename(newpath))
        complaint === nothing || return _api_error(400, complaint, false)
        try
            only_case ? Base.Filesystem.rename(path, newpath) : mv(path, newpath)
            sidecar = path * OUTPUT_CACHE_SUFFIX
            isfile(sidecar) && !ispath(newpath * OUTPUT_CACHE_SUFFIX) && mv(sidecar, newpath * OUTPUT_CACHE_SUFFIX)
        catch e
            return _api_error(500, "could not rename: $(sprint(showerror, e))", false)
        end
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], """{"ok": true}\n""")
    end
    HTTP.register!(router, "POST", "/api/v1/file/rename", _offloaded(serve_api_file_rename))

    function serve_api_file_mkdir(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        haskey(query, "path") || return _api_error(400, "pass ?path=/abs/folder", false)
        path = tamepath(query["path"])
        ispath(path) && return _api_error(409, "$(basename(path)) already exists", false)
        isdir(dirname(path)) || return _api_error(400, "no such directory: $(dirname(path))", false)
        complaint = _name_complaint(basename(path))
        complaint === nothing || return _api_error(400, complaint, false)
        try
            mkdir(path)
        catch e
            return _api_error(500, "could not make the folder: $(sprint(showerror, e))", false)
        end
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], """{"ok": true}\n""")
    end
    HTTP.register!(router, "POST", "/api/v1/file/mkdir", _offloaded(serve_api_file_mkdir))

    function serve_api_file_delete(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        haskey(query, "path") || return _api_error(400, "pass ?path=/abs/file", false)
        path = tamepath(query["path"])
        if file_helpers_active()
            # a hub: close the notebook where it runs (the workspace's child), then let a helper delete
            child = get(request.context, :workspace_session, nothing)
            child === nothing || _close_notebook_in_child(child, path)
            return relay_to_file_helper(request)
        end
        offload_blocking(() -> isfile(path)) || return _api_error(404, "not a file: $path", false)
        # if it's a notebook running in this session, shut it down first
        for nb in collect(values(session.notebooks))
            if isfile(nb.path) && realpath(nb.path) == realpath(path)
                SessionActions.shutdown(session, nb; keep_in_session=false, async=false, verbose=false)
            end
        end
        # …and under a hub, the notebook (if open) lives in the workspace's child server: ask it
        child = get(request.context, :workspace_session, nothing)
        child === nothing || _close_notebook_in_child(child, path)
        try
            offload_blocking() do
                rm(path)
                # a notebook's output cache goes with it
                sidecar = path * OUTPUT_CACHE_SUFFIX
                isfile(sidecar) && rm(sidecar)
            end
        catch e
            return _api_error(500, "could not delete: $(sprint(showerror, e))", false)
        end
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], """{"ok": true}\n""")
    end
    HTTP.register!(router, "POST", "/api/v1/file/delete", serve_api_file_delete)

    function serve_api_interrupt(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        fmt_text = _api_wants_text(query)
        notebook = _api_notebook_from_query(session, query)
        notebook === nothing && return _api_error(404, "notebook not found", fmt_text)

        # same logic as the :interrupt_all websocket message
        session_notebook = (session, notebook)
        workspace = WorkspaceManager.get_workspace(session_notebook; allow_creation=false)
        anything_running = workspace !== nothing && !isready(workspace.dowork_token) && any(c -> c.running, notebook.cells)
        if !notebook.wants_to_interrupt && anything_running
            notebook.wants_to_interrupt = true
            WorkspaceManager.interrupt_workspace(session_notebook)
        end
        HTTP.Response(200, fmt_text ? "interrupt requested\n" : """{"ok": true}\n""")
    end
    HTTP.register!(router, "POST", "/api/v1/notebook/interrupt", serve_api_interrupt)

    # Restart the notebook's worker process and re-run every cell — the agent-facing equivalent of the
    # editor's "restart" button (see restart_notebook_process! in Dynamic.jl). This is the recovery path
    # for a worker that has died/exited (Malt.TerminatedWorkerException, "Process exited"): `interrupt`
    # only stops a running cell and `run` needs a live process, so neither can revive a crashed kernel —
    # `restart` can. Blocking like /run: the response is held until the fresh process has re-run the
    # notebook, then reports the resulting cell states (error-count header, exit 1 for clients).
    function serve_api_restart(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        fmt_text = _api_wants_text(query)
        notebook = _api_notebook_from_query(session, query)
        notebook === nothing && return _api_error(404, "notebook not found — is it open in this server? (pass ?path=/abs/path.jl or ?id=<uuid>)", fmt_text)

        # same execution path as the browser's restart; synchronous so the HTTP call blocks until the re-run finishes
        restart_notebook_process!(session, notebook; run_async=false) ||
            return _api_error(409, "a restart is already in progress — wait for it and check `status`", fmt_text)

        n_off = count(_api_cell_is_off, notebook.cells)
        n_ran = length(notebook.cells) - n_off
        n_errored = count(c -> c.errored, notebook.cells)
        headers = [
            "Content-Type" => fmt_text ? "text/plain; charset=utf-8" : "application/json; charset=utf-8",
            "X-SpaceStation-Cells-Ran" => string(n_ran),
            "X-SpaceStation-Cells-Errored" => string(n_errored),
            "X-SpaceStation-Cells-Disabled" => string(n_off),
            "X-Pluto-Cells-Ran" => string(n_ran),
            "X-Pluto-Cells-Errored" => string(n_errored),
        ]
        if fmt_text
            lines = [_api_cell_text_line(notebook, i, c) for (i, c) in enumerate(notebook.cells)]
            off_note = n_off == 0 ? "" : "; $(n_off) disabled, not run"
            heavy = _api_heavy_outputs_note(notebook)
            isempty(heavy) || push!(lines, "NOTE: " * heavy)
            push!(lines, (n_errored == 0 ? "RESULT: restarted, $(n_ran) cells ran ok" : "RESULT: restarted, $(n_errored) of $(n_ran) cells errored") * off_note)
            HTTP.Response(200, headers, join(lines, "\n") * "\n")
        else
            body = _json(Pair[
                "ok" => n_errored == 0,
                "restarted" => true,
                "cells_ran" => n_ran,
                "cells_errored" => n_errored,
                "cells_disabled" => n_off,
                "process_status" => notebook.process_status,
                "cells" => [_api_cell_pairs(c) for c in notebook.cells],
            ])
            HTTP.Response(200, headers, body * "\n")
        end
    end
    HTTP.register!(router, "POST", "/api/v1/notebook/restart", serve_api_restart)

    # End an integrated-terminal shell for good (the tab's × button). Detaching a socket — hiding
    # the panel, switching dock, reloading — deliberately leaves the shell running for reattach, so
    # only an explicit tab close reaps it. Idempotent; a 200 either way (already-gone is success).
    function serve_api_terminal_close(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        tid = get(query, "tid", "")
        isempty(tid) && return _api_error(400, "pass ?tid=<terminal-id>", false)
        closed = close_terminal!(tid)
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], _json(Pair["ok" => true, "closed" => closed]) * "\n")
    end
    HTTP.register!(router, "POST", "/api/v1/terminal/close", serve_api_terminal_close)

    # A link that signs another browser in, once, within a few minutes (Authentication.jl). POST: it
    # makes something, and only a page of this origin may ask.
    function serve_api_sign_in_code(request::HTTP.Request)
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8", "Cache-Control" => "no-store"],
            _json(Pair["code" => new_sign_in_code(), "expires_in" => round(Int, SIGN_IN_CODE_LIFETIME[])]) * "\n")
    end
    HTTP.register!(router, "POST", "/api/v1/sign-in-code", serve_api_sign_in_code)

    # Which terminals exist (in this workspace: `?root=`). Answered by the process that owns them.
    function serve_api_terminals(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], _json(Pair["terminals" => list_terminals(get(query, "root", nothing))]) * "\n")
    end
    HTTP.register!(router, "GET", "/api/v1/terminals", serve_api_terminals)

    # What a terminal is running, so that its × can ask before stopping it. `{"running": null}` at a prompt.
    function serve_api_terminal_running(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        tid = get(query, "tid", "")
        isempty(tid) && return _api_error(400, "pass ?tid=<terminal-id>", false)
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], _json(Pair["running" => terminal_running(tid)]) * "\n")
    end
    # answered by the process that owns the terminals (in a hub: the hub itself), like `close` above
    HTTP.register!(router, "GET", "/api/v1/terminal/running", serve_api_terminal_running)

    # The agents a terminal can be started with (`/terminal?agent=<id>`), for the page's menu.
    function serve_api_agents(request::HTTP.Request)
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"],
            _json(Pair["agents" => [Pair["id" => id, "name" => name] for (id, name) in terminal_agents()]]) * "\n")
    end
    # (the person's own agents are read from a file in their home: off the serving thread, as every read of their files is)
    HTTP.register!(router, "GET", "/api/v1/agents", _offloaded(serve_api_agents))

    # `station open <file>`, `station new <notebook.jl>` and `station show …`, from a terminal: put
    # that file in front of the person, as a tab in the page that terminal is in. Two steps, by the
    # two that can do them: the workspace's own server opens the notebook (or says that it is
    # another kind of file), and this one, which owns the terminal, tells the pages that show it. The
    # page is told over the terminal's own connection, so the tab is there at once, in that page and
    # no other.
    #   focus=0   open the tab without bringing it in front (a command that only needs the notebook
    #             open, like `station run`, must not take the person away from what they are reading)
    #   cell=<id> bring that cell into view
    function serve_api_agent_open(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        tid = get(query, "tid", "")
        haskey(query, "path") || return _api_error(400, "pass ?path=/abs/file", true)
        t = lock(() -> get(COLLAB_TERMINALS, tid, nothing), COLLAB_TERMINALS_LOCK)
        t === nothing && return _api_error(404, "no such terminal: $(tid)", true)
        port, secret = _terminal_target(session, isempty(t.root) ? t.cwd : t.root)
        answer = try
            HTTP.post("http://127.0.0.1:$(port)/api/v1/ui/open";
                query=Dict("path" => query["path"], "new" => get(query, "new", "0"), "secret" => secret),
                connect_timeout=4, readtimeout=120, retry=false, status_exception=false)
        catch e
            return _api_error(503, "the workspace's server does not answer: $(sprint(showerror, e))", true)
        end
        body = strip(String(answer.body))
        answer.status == 200 || return HTTP.Response(answer.status, ["Content-Type" => "text/plain; charset=utf-8"], body * "\n")
        focus = get(query, "focus", "1") != "0"
        cell = get(query, "cell", "")
        told = tell_terminal_pages(t, """{"ui":{"open":$(body),"focus":$(focus),"cell":$(_json_string(cell))}}""")
        kind = something(match(r"\"kind\":\"(\w+)\"", body), (; captures=["file"])).captures[1]
        name = get(query, "name", "")   # the file as it was named on the command line
        isempty(name) && (name = query["path"])
        said = told == 0 ? "$(name) is open, and no browser has this terminal open to show it in" :
               focus ? "$(name) is in front of the person now" :
               "$(name) is open, as a tab in the person's browser (behind what they are looking at)"
        HTTP.Response(200, ["Content-Type" => "text/plain; charset=utf-8"], "$(kind == "notebook" ? "notebook" : "file"): $(said)\n")
    end
    HTTP.register!(router, "POST", "/api/v1/agent/open", serve_api_agent_open)

    # `station context`: what the person is looking at, as the page that shows this terminal says it
    # (the workspace, the tab in front, the cell the cursor is in, what is selected, the open tabs).
    function serve_api_agent_context(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        t = lock(() -> get(COLLAB_TERMINALS, get(query, "tid", ""), nothing), COLLAB_TERMINALS_LOCK)
        t === nothing && return _api_error(404, "no such terminal: $(get(query, "tid", ""))", true)
        format = get(query, "format", "text") == "json" ? "json" : "text"
        answer = ask_terminal_pages(t, "context"; format)
        answer === nothing && return _api_error(409, "no browser has this terminal open, or it did not answer: there is nobody to ask what they are looking at", true)
        HTTP.Response(200, ["Content-Type" => (format == "json" ? "application/json" : "text/plain") * "; charset=utf-8"], rstrip(answer) * "\n")
    end
    HTTP.register!(router, "GET", "/api/v1/agent/context", serve_api_agent_context)

    # The workspace server's half of the above: open the notebook at `path` (made first, with
    # `new=1`), or say that the file is not a notebook. `{"kind": "notebook", "id": …, "path": …}`.
    function serve_api_ui_open(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        haskey(query, "path") || return _api_error(400, "pass ?path=/abs/file", true)
        path = tamepath(query["path"])
        if get(query, "new", "0") == "1"
            endswith(path, ".jl") || return _api_error(400, "a notebook's name ends in .jl: $(basename(path))", true)
            ispath(path) && return _api_error(409, "there is already a file at $(path) (open it with `station open`)", true)
            isdir(dirname(path)) || return _api_error(400, "no such folder: $(dirname(path))", true)
            try
                save_notebook(emptynotebook(path))
            catch e
                return _api_error(500, "could not make the notebook: $(sprint(showerror, e))", true)
            end
        end
        isfile(path) || return _api_error(404, "no such file: $(path)", true)
        if !_is_pluto_notebook_file(path)
            return HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], _json(Pair["kind" => "file", "path" => path]) * "\n")
        end
        notebook = try
            SessionActions.open(session, path; run_async=true)
        catch e
            e isa SessionActions.NotebookIsRunningException || return _api_error(422, "this notebook does not load: $(sprint(showerror, e))\nIts layout is described by `station guide notebook`.", true)
            e.notebook
        end
        HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], _json(Pair["kind" => "notebook", "id" => string(notebook.notebook_id), "path" => path]) * "\n")
    end
    HTTP.register!(router, "POST", "/api/v1/ui/open", leaf_only(session, serve_api_ui_open))

    # `station check <notebook.jl>`: the file as it is on disk, read and analysed, never run
    # (NotebookCheck.jl). 200 with the report either way; `X-SpaceStation-Check: ok | problems`.
    function serve_api_notebook_check(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        haskey(query, "path") || return _api_error(400, "pass ?path=/abs/notebook.jl", true)
        path = tamepath(query["path"])
        isfile(path) || return _api_error(404, "no such file: $(path)", true)
        ok, report = check_notebook_file(path)
        HTTP.Response(200, ["Content-Type" => "text/plain; charset=utf-8", "X-SpaceStation-Check" => ok ? "ok" : "problems"], report)
    end
    HTTP.register!(router, "GET", "/api/v1/notebook/check", leaf_only(session, serve_api_notebook_check))
end
