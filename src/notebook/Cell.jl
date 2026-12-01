import UUIDs: UUID, uuid1

# Hello! 👋 Check out the `Cell` struct.


const METADATA_DISABLED_KEY = "disabled"
const METADATA_SHOW_LOGS_KEY = "show_logs"
const METADATA_SKIP_AS_SCRIPT_KEY = "skip_as_script"
const METADATA_ALWAYS_STALE_KEY = "always_stale"

# Make sure to keep this in sync with DEFAULT_CELL_METADATA in ../frontend/components/Editor.js
const DEFAULT_CELL_METADATA = Dict{String, Any}(
    METADATA_DISABLED_KEY => false,
    METADATA_SHOW_LOGS_KEY => true,
    METADATA_SKIP_AS_SCRIPT_KEY => false,
    METADATA_ALWAYS_STALE_KEY => false,
)

Base.@kwdef struct CellOutput
    body::Union{Nothing,String,Vector{UInt8},Dict}=nothing
    mime::MIME=MIME("text/plain")
    rootassignee::Union{Symbol,Nothing}=nothing

    "Time that the last output was created, used only on the frontend to rerender the output"
    last_run_timestamp::Float64=0
    
    "Whether `this` inside `<script id=something>` should refer to the previously returned object in HTML output. This is used for fancy animations. true iff a cell runs as a reactive consequence."
    persist_js_state::Bool=false

    "Whether this cell uses @use_state or @use_effect"
    has_pluto_hook_features::Bool=false
end

# How heavy a notebook is to open. A page is sent every cell's output before it shows the first
# cell, in one message. A notebook whose figure cells each embedded a 10 MB image came to 290 MB,
# and its page stayed on "Loading cells…" with nothing said about why. So the size is known, cheaply
# (no serialisation: the lengths of what is there), and said: to the page before the download
# starts, and to an agent in `station status` and after `station run`.
"An output this large is named: one of them is felt every time the notebook is opened."
const HEAVY_OUTPUT_BYTES = 1_000_000
"Outputs that add up to this much are said to be heavy: the page downloads them all before it shows a cell."
const HEAVY_NOTEBOOK_BYTES = 20_000_000

_shown_bytes(::Nothing) = 0
_shown_bytes(x::Union{AbstractString,Symbol}) = sizeof(x)
_shown_bytes(x::AbstractArray{<:Number}) = sizeof(x)
_shown_bytes(x::Union{AbstractArray,Tuple}) = sum(_shown_bytes, x; init=0)
_shown_bytes(x::AbstractDict) = sum(_shown_bytes(k) + _shown_bytes(v) for (k, v) in x; init=0)
_shown_bytes(x::Pair) = _shown_bytes(x.first) + _shown_bytes(x.second)
_shown_bytes(x) = 8

"As a person reads a size: `850 KB`, `12.9 MB`, `292 MB`."
function human_bytes(n::Integer)::String
    n < 1_000 && return "$(n) B"
    n < 999_500 && return "$(round(Int, n / 1_000)) KB"
    mb = n / 1_000_000
    mb < 99.95 ? "$(round(mb; digits=1)) MB" : "$(round(Int, mb)) MB"
end

struct CellDependencies{T} # T == Cell, but this has to be parametric to avoid a circular dependency of the structs
    downstream_cells_map::Dict{Symbol,Vector{T}}
    upstream_cells_map::Dict{Symbol,Vector{T}}
    precedence_heuristic::Int
end

"The building block of a `Notebook`. Contains code, output, reactivity data, mitochondria and ribosomes."
Base.@kwdef mutable struct Cell <: PlutoDependencyExplorer.AbstractCell
    "Because Cells can be reordered, they get a UUID. The JavaScript frontend indexes cells using the UUID."
    cell_id::UUID=uuid1()

    code::String=""
    code_folded::Bool=false
    
    output::CellOutput=CellOutput()
    queued::Bool=false
    running::Bool=false

    published_objects::Dict{String,Any}=Dict{String,Any}()
    
    logs::Vector{Dict{String,Any}}=Vector{Dict{String,Any}}()
    
    errored::Bool=false
    runtime::Union{Nothing,UInt64}=nothing

    "Set when this cell's code (or an upstream cell's code) changed without running, e.g. because the notebook file was edited externally while `on_code_change = \"lazy\"`. The displayed output no longer matches the current code. Cleared when the cell runs."
    stale::Bool=false

    "Hash of the output this cell last produced. Used as input to downstream cells' `execution_key`s (a verifying trace, like a build system): if a cell re-runs but produces the same result, downstream execution keys are unchanged, so downstream cells marked stale can be un-marked without running (early cutoff)."
    result_hash::UInt64=zero(UInt64)

    "The `execution_key` (own code + immediate upstream result hashes) at the moment the displayed output was produced. A cell is verifiably up-to-date iff this matches its current execution key and no upstream cell is stale."
    execution_key_produced::UInt64=zero(UInt64)

    "Plain-text view of the cell's value, captured in the worker at format time (for agents and the cache sidecar). Empty for errored/suppressed outputs."
    output_text::String=""

    "True when this cell's output was restored from the output cache: the *display* is current, but the cell's variables do not exist in the workspace (it never ran in this process). Cold cells are pulled in like stale cells when a dependent runs. Cleared when the cell runs. Not persisted."
    workspace_cold::Bool=false

    # note that this field might be moved somewhere else later. If you are interested in visualizing the cell dependencies, take a look at the cell_dependencies field in the frontend instead.
    cell_dependencies::CellDependencies{Cell}=CellDependencies{Cell}(Dict{Symbol,Vector{Cell}}(), Dict{Symbol,Vector{Cell}}(), 99)

    depends_on_disabled_cells::Bool=false
    depends_on_skipped_cells::Bool=false

    metadata::Dict{String,Any}=copy(DEFAULT_CELL_METADATA)
end

Cell(cell_id, code) = Cell(; cell_id, code)
Cell(code) = Cell(uuid1(), code)

cell_id(cell::Cell) = cell.cell_id

"The bytes of a cell's output that a page is sent, near enough: what it shows, and what it published."
output_bytes(cell::Cell)::Int = _shown_bytes(cell.output.body) + _shown_bytes(cell.published_objects)
"The same for a set of cells: what opening them costs a page."
output_bytes(cells)::Int = sum(output_bytes, cells; init=0)

function Base.convert(::Type{Cell}, cell::Dict)
	Cell(
        cell_id=UUID(cell["cell_id"]),
        code=cell["code"],
        code_folded=cell["code_folded"],
        metadata=cell["metadata"],
    )
end

"Returns whether or not the cell is **explicitely** disabled."
is_disabled(c::Cell) = get(c.metadata, METADATA_DISABLED_KEY, DEFAULT_CELL_METADATA[METADATA_DISABLED_KEY])
set_disabled(c::Cell, value::Bool) = if value == DEFAULT_CELL_METADATA[METADATA_DISABLED_KEY]
    delete!(c.metadata, METADATA_DISABLED_KEY)
else
    c.metadata[METADATA_DISABLED_KEY] = value
end
can_show_logs(c::Cell) = get(c.metadata, METADATA_SHOW_LOGS_KEY, DEFAULT_CELL_METADATA[METADATA_SHOW_LOGS_KEY])
is_skipped_as_script(c::Cell) = get(c.metadata, METADATA_SKIP_AS_SCRIPT_KEY, DEFAULT_CELL_METADATA[METADATA_SKIP_AS_SCRIPT_KEY])
"Cells marked `always_stale` (e.g. impure cells using `rand()`, time, or I/O) are never un-marked by execution-key verification, and their cached outputs are never trusted across restarts."
is_always_stale(c::Cell) = get(c.metadata, METADATA_ALWAYS_STALE_KEY, DEFAULT_CELL_METADATA[METADATA_ALWAYS_STALE_KEY])
must_be_commented_in_file(c::Cell) = is_disabled(c) || is_skipped_as_script(c) || c.depends_on_disabled_cells || c.depends_on_skipped_cells
