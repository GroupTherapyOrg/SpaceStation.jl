# The user's environment, as opposed to this server's.
#
# On a cluster a hub runs from a runtime staged on the node's own disk (webserver/node/runtime.sh),
# with an environment cut down to match: a PATH without directories on shared storage (looking a
# program up walks PATH, and each entry is a question to a filesystem), no LD_LIBRARY_PATH, its own
# depot and TMPDIR. What the hub STARTS for the user is another matter: a terminal, a workspace
# server and its notebooks must see the environment the user launched from (their PATH, their
# modules, their scheduler variables, their Julia and depot). The launcher saves that environment
# to a file on the node before it cuts it down (`env -0`), and names the file in
# SPACESTATION_USER_ENV_FILE. Without the variable this is simply the process environment.

# A server can be started from inside another program's session: an agent is asked to start
# SpaceStation, and does it from its own shell. That shell's environment names the agent's session
# (its id, the socket and token it is messaged through, that whatever runs in it is a child of it),
# and everything a server starts would inherit that: a Claude Code started in a SpaceStation terminal
# took itself for a child of the session that had started the server, and said "Transcript saving
# is off". These belong to one session of one program and are never passed on. (What a person SETS
# for such a program, like CLAUDE_CONFIG_DIR or an API key, is theirs and stays.)
const FOREIGN_SESSION_VARIABLES = Set{String}([
    "CLAUDECODE", "CLAUDE_PID", "CLAUDE_EFFORT",
    "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_EXECPATH", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_SESSION_ATTENDED",
    "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_CHILD_NOTES_DIR",
    "CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN",
    "CLAUDE_CODE_SSE_PORT", "ENABLE_IDE_INTEGRATION",
    "CODEX_THREAD_ID", "CODEX_SANDBOX", "CODEX_SANDBOX_NETWORK_DISABLED",
])

"Take the session of whatever program started this server out of its environment, once, before it starts anything."
function forget_foreign_session!()
    for name in FOREIGN_SESSION_VARIABLES
        haskey(ENV, name) && delete!(ENV, name)
    end
end

const _user_env_cache = Ref{Union{Nothing,Dict{String,String}}}(nothing)
const _user_env_lock = ReentrantLock()

"Parse `env -0` output: NUL-separated `NAME=value` entries (values may contain newlines and `=`)."
function parse_env0(bytes::AbstractVector{UInt8})::Dict{String,String}
    env = Dict{String,String}()
    for entry in split(String(copy(bytes)), '\0'; keepempty=false)
        i = findfirst('=', entry)
        (i === nothing || i == firstindex(entry)) && continue
        env[String(entry[1:prevind(entry, i)])] = String(entry[nextind(entry, i):end])
    end
    env
end

"A fresh copy of the environment to give to what the user runs. Read once (the file is on the node's disk)."
function user_env()::Dict{String,String}
    lock(_user_env_lock) do
        if _user_env_cache[] === nothing
            file = get(ENV, "SPACESTATION_USER_ENV_FILE", "")
            _user_env_cache[] = try
                isempty(file) ? nothing : parse_env0(read(file))
            catch e
                @warn "SpaceStation: the saved user environment could not be read; terminals and notebooks get this server's own, reduced environment" file error = sprint(showerror, e) maxlog = 1
                nothing
            end
            _user_env_cache[] === nothing && return filter!(p -> first(p) ∉ FOREIGN_SESSION_VARIABLES, Dict{String,String}(ENV)) # not cached: ENV can change
        end
        filter!(p -> first(p) ∉ FOREIGN_SESSION_VARIABLES, copy(_user_env_cache[]))
    end
end

"The user's home directory: this server's own HOME is inside its runtime when it was started from one."
user_home()::String = (h = get(ENV, "SPACESTATION_USER_HOME", ""); isempty(h) ? homedir() : h)

"The julia and the project a workspace server runs with: the user's own when the launcher named them, else this process's."
function user_julia_command()::Cmd
    julia = get(ENV, "SPACESTATION_USER_JULIA", "")
    isempty(julia) ? Base.julia_cmd() : `$julia`
end
function user_project_dir()::String
    dir = get(ENV, "SPACESTATION_USER_PROJECT", "")
    isempty(dir) || return dir
    proj = something(Base.active_project(), "")
    isempty(proj) ? pkgdir(@__MODULE__) : dirname(proj)
end
