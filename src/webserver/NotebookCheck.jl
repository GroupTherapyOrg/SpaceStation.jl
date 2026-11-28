###
# `station check <notebook.jl>`: is this file a notebook that opens, and that can run?
#
# For whoever changed the file by hand, an agent above all. Two kinds of mistake are found without
# running anything, and each is said with the cell it is in and what to do about it:
#
#  - the LAYOUT of the file: a cell under a marker that has no line in the "Cell order" block (it
#    would not be shown), a line there for a cell that does not exist, an id used twice, an id that
#    is not a UUID, no order block at all;
#  - the CODE, as Pluto reads it: a cell that does not parse, a cell with more than one expression,
#    a name defined in two cells, cells that need each other in a circle.
#
# It reads the file as it is on disk. The notebook does not have to be open, and nothing is changed.
###

const _CHECK_UUID = r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"

# The two blocks at the end in which Pluto keeps the notebook's packages. They have the form of
# cells, and Pluto lists them in the order block when it saves; a file written by hand has neither.
# Both are right, so they are left out of the count on both sides.
const _CHECK_PACKAGE_CELLS = ("00000000-0000-0000-0000-000000000001", "00000000-0000-0000-0000-000000000002")

"The first line of a cell's code, cut short: to tell a person which cell an id is."
function _check_gist(code::AbstractString)::String
    line = strip(first(split(strip(code), '\n'; limit=2)))
    isempty(line) ? "(empty)" : (length(line) > 60 ? first(line, 57) * "…" : String(line))
end

"""
    check_notebook_text(text) -> (problems::Vector{String}, cells::Vector{String})

The layout of a notebook file's text: what is wrong with it, and the ids of its cells in file order.
"""
function check_notebook_text(text::AbstractString)
    problems = String[]
    lines = split(text, '\n')
    if isempty(lines) || rstrip(lines[1], '\r') != _notebook_header
        push!(problems, "the first line is not `$(_notebook_header)`: this is not a notebook file")
        return problems, String[]
    end
    defined = String[]      # ids under a `# ╔═╡ <id>` marker, in file order
    ordered = String[]      # ids in the order block
    order_at = nothing
    for (i, raw) in enumerate(lines)
        line = rstrip(raw, '\r')
        if line == "# ╔═╡ Cell order:"
            order_at === nothing || push!(problems, "line $(i): a second `# ╔═╡ Cell order:` block (the first is at line $(order_at)); there is one, at the end")
            order_at = something(order_at, i)
        elseif startswith(line, "# ╔═╡ ")
            id = String(strip(line[ncodeunits("# ╔═╡ ")+1:end]))
            id in _CHECK_PACKAGE_CELLS && continue
            if order_at !== nothing
                push!(problems, "line $(i): the cell `$(id)` comes after the `# ╔═╡ Cell order:` block; cells go before it")
            end
            occursin(_CHECK_UUID, id) || push!(problems, "line $(i): `$(id)` is not a cell id (a lowercase UUID like 3e1f0c2a-7d4b-4c1e-9a52-0b6d8f1e2a31)")
            id in defined && push!(problems, "line $(i): the id `$(id)` is used by two cells; give one of them a fresh UUID")
            push!(defined, id)
        elseif order_at !== nothing && (startswith(line, "# ╠═") || startswith(line, "# ╟─"))
            id = String(strip(line[ncodeunits("# ╠═")+1:end]))
            id in _CHECK_PACKAGE_CELLS && continue
            id in ordered && push!(problems, "line $(i): `$(id)` is in the order block twice")
            push!(ordered, id)
        end
    end
    if order_at === nothing
        push!(problems, "there is no `# ╔═╡ Cell order:` block at the end: every cell needs a line there (`# ╠═<id>` shown, `# ╟─<id>` folded)")
    else
        for id in defined
            id in ordered || push!(problems, "the cell `$(id)` has no line in the `# ╔═╡ Cell order:` block, so it is not part of the notebook: add `# ╠═$(id)` where it should show")
        end
        for id in ordered
            id in defined || push!(problems, "the order block names `$(id)`, and there is no cell with that id: remove the line, or add the cell under `# ╔═╡ $(id)`")
        end
    end
    problems, defined
end

"What Pluto's own reading of the code finds, per cell, without running it."
function check_notebook_code(path::AbstractString)::Vector{String}
    problems = String[]
    notebook = try
        load_notebook_nobackup(String(path))
    catch e
        push!(problems, "Pluto cannot load the file: $(first(sprint(showerror, e), 300))")
        return problems
    end
    topology = try
        updated_topology(notebook.topology, notebook, notebook.cells)
    catch e
        push!(problems, "the cells could not be analysed: $(first(sprint(showerror, e), 300))")
        return problems
    end
    for cell in notebook.cells
        parsed = topology.codes[cell].parsedcode
        parsed isa Expr || continue
        for inner in parsed.args
            (inner isa Expr && inner.head === :call && length(inner.args) == 2 && inner.args[1] == :(PlutoRunner.throw_syntax_error)) || continue
            what = inner.args[2]
            said = if what isa AbstractString && occursin("extra token after end of expression", what)
                "more than one expression in one cell: wrap them in `begin … end`, or give each its own cell"
            else
                message = what isa AbstractString ? what : sprint(showerror, what)
                # Julia's own words for it are on the line that points at the place: `#   └ ── premature end of input`
                pointed = match(r"── (.+)", message)
                "does not parse: " * (pointed === nothing ? String(first(split(strip(message), '\n'))) : String(strip(pointed.captures[1])))
            end
            push!(problems, "cell `$(cell.cell_id)` (`$(_check_gist(cell.code))`): $(said)")
        end
    end
    order = try
        topological_order(topology)
    catch e
        push!(problems, "the order of execution could not be worked out: $(first(sprint(showerror, e), 300))")
        return problems
    end
    seen = Set{String}()
    for cell in notebook.cells
        haskey(order.errable, cell) || continue
        error = order.errable[cell]
        message = String(first(split(sprint(showerror, error), '\n')))
        # one line for a group of cells that share the mistake, naming all of them
        message in seen && continue
        push!(seen, message)
        together = [c for c in notebook.cells if haskey(order.errable, c) && first(split(sprint(showerror, order.errable[c]), '\n')) == message]
        fix = nameof(typeof(error)) === :MultipleDefinitionsError ? "a name is defined in ONE cell: keep one, or put them together in one `begin … end`" :
              "put the cells that need each other into one `begin … end` cell"
        push!(problems, "$(message), in cells " * join(("`$(c.cell_id)` (`$(_check_gist(c.code))`)" for c in together), " and ") * ": $(fix)")
    end
    problems
end

"""
    check_notebook_file(path) -> (ok::Bool, report::String)

Everything `station check` says about one file.
"""
function check_notebook_file(path::AbstractString)::Tuple{Bool,String}
    text = try
        read(String(path), String)
    catch e
        return false, "cannot read $(path): $(sprint(showerror, e))\n"
    end
    layout, cells = check_notebook_text(text)
    # the code is only looked at when the layout holds: a file that is cut wrong parses as nonsense
    code = isempty(layout) ? check_notebook_code(path) : String[]
    problems = vcat(layout, code)
    if isempty(problems)
        return true, "ok: $(length(cells)) cell$(length(cells) == 1 ? "" : "s"), the layout is right, and nothing in the code stops it from running\n"
    end
    report = IOBuffer()
    println(report, length(problems) == 1 ? "1 problem:" : "$(length(problems)) problems:")
    for p in problems
        println(report, "  - ", p)
    end
    isempty(layout) || println(report, "(the code is checked once the layout is right; `station guide notebook` describes the layout)")
    false, String(take!(report))
end
