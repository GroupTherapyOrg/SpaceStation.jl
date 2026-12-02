# A heavy image is sent to a live page as an address, not as bytes inside the notebook's state.
#
# A page is sent every cell's output before it shows the first cell, in one message. Decoding that
# message costs a browser many times its size at once: 30 MB of outputs took 700 MB, and a notebook
# whose figure cells added up to 290 MB crashed the tab (measured: unresponsive after 6 s, gone
# after 19 s, on the same machine as the server).
#
# Nothing here is new. A document that embeds its images as `data:` addresses is turned into one
# that refers to them, the bytes being served next to it: pandoc's `--extract-media`, nbconvert's
# `ExtractOutputPreprocessor`, what Quarto and Jupyter Book do with a notebook's figures. And an
# image that is referred to is loaded by the browser when it comes near the screen
# (`<img loading="lazy">`, part of HTML): scheduling, caching and memory are the browser's.
#
# So Pluto's own loading is left as it is. The notebook's state, the moment an output is drawn, the
# component that draws it, scripts, bonds: all as before. The one difference is where an `<img>`
# gets its bytes.
#
# - `cell.output` is never changed. Whether a cell is stale, running or errored, what the output
#   cache saves, what `station` answers and what an export contains all read the cell. Only the
#   copy a live page is sent differs (`notebook_to_js(…; for_page=true)`, which only
#   `send_notebook_changes!` asks for).
# - Two kinds of output are concerned, and only when they are heavy:
#     an image (`image/png`, …): the page is sent its address in place of its bytes;
#     HTML with heavy `<img src="data:image/…;base64,…">` in it: each such `src` becomes an address.
#   HTML that runs anything (a script, a bond, a frame, an event handler) is sent whole, as is a
#   whole page of HTML, which Pluto draws in a frame. Everything that is not an image or HTML
#   (errors, tables, trees, text, logs) is not looked at.
# - A notebook with no such output is sent exactly what it was sent before.
# - `SPACESTATION_DEFER_HEAVY_OUTPUTS=0` turns it off.

import Base64

"Only an output of this size or more is looked at."
const DEFERRED_OUTPUT_BYTES = Ref(HEAVY_OUTPUT_BYTES)
"Inside HTML, only an embedded image whose `data:` address is this long or longer is referred to: an icon stays where it is."
const DEFERRED_IMAGE_BYTES = Ref(64_000)

defers_heavy_outputs() = get(ENV, "SPACESTATION_DEFER_HEAVY_OUTPUTS", "1") != "0"

"""
What a live page is sent in place of a heavy image output: the fields of a `CellOutput`, with the
image's address as its `body`, and `body_is_address` to say so. An immutable struct of plain
values: two made from the same output are `===`, so nothing is sent again when nothing changed.
"""
struct ImageByAddress
    body::String
    mime::MIME
    rootassignee::Union{Symbol,Nothing}
    last_run_timestamp::Float64
    persist_js_state::Bool
    has_pluto_hook_features::Bool
    body_is_address::Bool
    "its size in pixels where that is known (0 where not): the page makes room for it before it is loaded"
    width::Int
    height::Int
end

const _IMAGE_MIMES = ("image/png", "image/jpg", "image/jpeg", "image/gif", "image/bmp", "image/svg+xml")
"The types an embedded image may be served as. Anything else is left where it is."
const _EMBEDDED_IMAGE_MIMES = ("image/png", "image/jpg", "image/jpeg", "image/gif", "image/bmp", "image/webp", "image/avif", "image/svg+xml")
# anything that runs or reports back: a script, a bond (a widget whose value cells depend on), a
# frame, or an event handler written into a tag
const _ACTIVE_HTML = r"<\s*(script|bond|iframe|object|embed)\b|\son[a-z]+\s*="i
_is_whole_page(html::AbstractString) = (s = lstrip(first(html, 200)); startswith(lowercase(first(s, 9)), "<!doctype") || startswith(lowercase(first(s, 5)), "<html"))

"The address of a cell's output for a page: relative, so that it holds behind any prefix the page itself is served under."
_output_address(notebook_id::UUID, cell::Cell, output::CellOutput, part::Union{Int,Nothing}=nothing) =
    "./celloutput?id=$(notebook_id)&cell=$(cell.cell_id)&t=$(output.last_run_timestamp)" * (part === nothing ? "" : "&part=$(part)")

const _BASE64_BYTES = let ok = falses(256)
    for c in ('A':'Z'..., 'a':'z'..., '0':'9'..., '+', '/', '=')
        ok[Int(c)+1] = true
    end
    ok
end

const _EmbeddedImage = NamedTuple{(:address, :mime, :payload, :said),Tuple{UnitRange{Int},String,UnitRange{Int},String}}

const _PNG_SIGNATURE = UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
const _PNG_IHDR = UInt8['I', 'H', 'D', 'R']

"The pixel size of a PNG, read from the start of its file (the signature, then the `IHDR` chunk), or `nothing`."
function _png_size(bytes::AbstractVector{UInt8})
    (length(bytes) >= 24 && bytes[1:8] == _PNG_SIGNATURE && bytes[13:16] == _PNG_IHDR) || return nothing
    be(r) = (UInt32(bytes[r[1]]) << 24) | (UInt32(bytes[r[2]]) << 16) | (UInt32(bytes[r[3]]) << 8) | UInt32(bytes[r[4]])
    w, h = be(17:20), be(21:24)
    (0 < w <= 100_000 && 0 < h <= 100_000) ? (Int(w), Int(h)) : nothing
end

# Did the author of an <img> say how large it is to be? Then nothing is added about its size: a
# `width` attribute, a `height`, or a style that speaks of either (`max-width` alone does not).
const _STYLE_ATTRIBUTE = r"\sstyle\s*=\s*(\"[^\"]*\"|'[^']*')"i
function _author_sized(said::AbstractString)::Bool
    occursin(r"\s(width|height)\s*="i, said) && return true
    m = match(_STYLE_ATTRIBUTE, said)
    m !== nothing && occursin(r"width|height"i, replace(m.captures[1], r"max-width"i => ""))
end

"""
What is written into an `<img>` after its `src`, once that is an address.

`loading="lazy"`: the browser fetches it when it comes near the screen. That only works for an image
whose place is known: one with no size is a point, a column of points is all "near the screen", and
they are all fetched at once (HTML says to give the size; measured here: 28 of 29). So a PNG is
given its `width` and `height`, read from its first bytes, unless its author said something about
its size. They stand for its shape, not for a demand: `data-pluto-sized` is what the stylesheet
gives `height: auto`, so that an image wider than the cell is scaled, not squeezed.
"""
function _image_attributes(image::_EmbeddedImage, size)::String
    attributes = occursin(r"\sloading\s*="i, image.said) ? "" : " loading=\"lazy\""
    occursin(r"\sdecoding\s*="i, image.said) || (attributes *= " decoding=\"async\"")
    (size === nothing || _author_sized(image.said)) && return attributes
    attributes * " width=\"$(size[1])\" height=\"$(size[2])\" data-pluto-sized"
end

"""
The heavy images embedded in `html`: for each, the byte range of its `data:` address (what stands
between the quotes of the `src`), its type, and the byte range of the base64 that follows.

Found by looking for what an embedded image is, letter for letter, and by nothing looser:
`<img … src="data:image/TYPE;base64,PAYLOAD"` with either kind of quote, the payload nothing but
base64. Anything else that looks a little like it is not touched.
"""
function _embedded_images(html::String)
    found = _EmbeddedImage[]
    units = codeunits(html)
    n = length(units)
    i = 1
    while true
        hit = findnext("data:image/", html, i)
        hit === nothing && break
        start = first(hit)
        i = last(hit) + 1
        start >= 6 || continue
        quote_byte = units[start-1]
        (quote_byte == UInt8('"') || quote_byte == UInt8('\'')) || continue
        # before the quote: `src`, `=`, with spaces allowed around the `=`
        k = start - 2
        while k >= 1 && units[k] in (UInt8(' '), UInt8('\t'), UInt8('\n'), UInt8('\r')); k -= 1; end
        (k >= 1 && units[k] == UInt8('=')) || continue
        k -= 1
        while k >= 1 && units[k] in (UInt8(' '), UInt8('\t'), UInt8('\n'), UInt8('\r')); k -= 1; end
        (k >= 4 && lowercase(String(units[k-2:k])) == "src" && units[k-3] in (UInt8(' '), UInt8('\t'), UInt8('\n'), UInt8('\r'))) || continue
        # the tag it is an attribute of is an <img>: the nearest `<` before it starts one, with no `>` in between
        tag_start = findprev(==(UInt8('<')), units, k)
        tag_start === nothing && continue
        first_close = findnext(==(UInt8('>')), units, tag_start)
        (first_close === nothing || first_close < start) && continue
        (tag_start + 4 <= n && lowercase(String(units[tag_start+1:tag_start+3])) == "img" && units[tag_start+4] in (UInt8(' '), UInt8('\t'), UInt8('\n'), UInt8('\r'))) || continue
        # the type, then `;base64,`
        semicolon = findnext(==(UInt8(';')), units, start)
        (semicolon !== nothing && semicolon - start <= 40) || continue
        mime = lowercase(String(units[start+5:semicolon-1]))
        mime in _EMBEDDED_IMAGE_MIMES || continue
        (semicolon + 7 <= n && String(units[semicolon:semicolon+7]) == ";base64,") || continue
        first_payload = semicolon + 8
        stop = first_payload
        while stop <= n && _BASE64_BYTES[units[stop]+1]; stop += 1; end
        (stop <= n && units[stop] == quote_byte) || continue # it ends with the quote it began with, and held nothing but base64
        i = stop + 1
        stop - start >= DEFERRED_IMAGE_BYTES[] || continue
        tag_end = findnext(==(UInt8('>')), units, stop)
        tag_end === nothing && continue
        # the rest of the tag, without the image: what its author said about it
        push!(found, (address=start:stop-1, mime=mime, payload=first_payload:stop-1, said=String(units[tag_start:start-1]) * String(units[stop:tag_end])))
    end
    found
end

"What is remembered about a cell's present output: which output, what a page is sent for it, and where its embedded images are."
struct _PageCopy
    last_run_timestamp::Float64
    bytes::Int
    output::Union{CellOutput,ImageByAddress}
    images::Vector{_EmbeddedImage}
end
# By cell, for the cell's present output (an output is never changed in place: a run makes a new
# one, with a new time). Without this a 10 MB body would be read through every time the notebook's
# state is sent, which during a run is many times a second.
const _PAGE_COPIES = WeakKeyDict{Cell,_PageCopy}()
const _PAGE_COPIES_LOCK = ReentrantLock()

function _page_copy(notebook_id::UUID, cell::Cell, output::CellOutput)::_PageCopy
    body = output.body
    known = lock(() -> get(_PAGE_COPIES, cell, nothing), _PAGE_COPIES_LOCK)
    known !== nothing && known.last_run_timestamp == output.last_run_timestamp && known.bytes == sizeof(body) && return known
    no_images = _EmbeddedImage[]
    mime = string(output.mime)
    copy = if mime in _IMAGE_MIMES
        size = mime == "image/png" && body isa Vector{UInt8} ? _png_size(body) : nothing
        _PageCopy(output.last_run_timestamp, sizeof(body), ImageByAddress(_output_address(notebook_id, cell, output), output.mime, output.rootassignee,
            output.last_run_timestamp, output.persist_js_state, output.has_pluto_hook_features, true, something(size, (0, 0))...), no_images)
    elseif mime == "text/html" && body isa String && !_is_whole_page(body) && !occursin(_ACTIVE_HTML, body)
        images = _embedded_images(body)
        if isempty(images)
            _PageCopy(output.last_run_timestamp, sizeof(body), output, no_images)
        else
            io = IOBuffer(; sizehint=sizeof(body) - sum(x -> length(x.address), images) + 200 * length(images))
            at = 1
            for (k, image) in enumerate(images)
                write(io, view(codeunits(body), at:first(image.address)-1))
                write(io, _output_address(notebook_id, cell, output, k))
                size = image.mime == "image/png" && length(image.payload) >= 32 ? (try
                    _png_size(Base64.base64decode(String(codeunits(body)[first(image.payload):first(image.payload)+31])))
                catch
                    nothing
                end) : nothing
                write(io, Char(codeunit(body, last(image.address) + 1)), _image_attributes(image, size)) # after the quote that closes the `src`
                at = last(image.address) + 2
            end
            write(io, view(codeunits(body), at:sizeof(body)))
            light = CellOutput(; body=String(take!(io)), mime=output.mime, rootassignee=output.rootassignee, last_run_timestamp=output.last_run_timestamp,
                persist_js_state=output.persist_js_state, has_pluto_hook_features=output.has_pluto_hook_features)
            _PageCopy(output.last_run_timestamp, sizeof(body), light, images)
        end
    else
        _PageCopy(output.last_run_timestamp, sizeof(body), output, no_images)
    end
    lock(() -> (_PAGE_COPIES[cell] = copy), _PAGE_COPIES_LOCK)
    copy
end

"The output of `cell` as a live page is sent it: the output itself, unless it is heavy and an image, or HTML with heavy images in it."
function page_output(notebook_id::UUID, cell::Cell)::Union{CellOutput,ImageByAddress}
    output = cell.output
    body = output.body
    (body isa Union{String,Vector{UInt8}} && sizeof(body) >= DEFERRED_OUTPUT_BYTES[]) || return output
    _page_copy(notebook_id, cell, output).output
end

"What the state of a notebook's cells weighs as a live page is sent it: without what it is sent an address for."
function page_bytes(notebook::Notebook)::Int
    defers_heavy_outputs() || return output_bytes(notebook.cells)
    sum(notebook.cells; init=0) do c
        sent = page_output(notebook.notebook_id, c)
        sent === c.output ? output_bytes(c) : output_bytes(c) - sizeof(c.output.body) + sizeof(sent.body)
    end
end

"""
`GET /celloutput?id=<notebook>&cell=<cell>&t=<last_run_timestamp>[&part=<n>]`: an image of that
cell's output, as bytes: the output itself when it is an image, or with `part` the n-th image
embedded in its HTML. `t` is the output the page was told about: when the cell has run again since,
the answer is 409 (the state that tells the page so brings a new address). Only ever an image, sent
as an image and under a policy that lets it do nothing: an address typed into a browser cannot make
this server show somebody's HTML, nor run what an SVG may carry.
"""
function register_deferred_output_route!(router, session::ServerSession)
    plain(status, text) = HTTP.Response(status, ["Content-Type" => "text/plain; charset=utf-8", "Cache-Control" => "no-store"], text)
    # An address names one output of one run (the run's time is in it), so what is behind it never
    # changes and the browser may keep it. An output with no time could be another one tomorrow.
    image(mime, bytes, output) = HTTP.Response(200, [
        "Content-Type" => mime,
        "X-Content-Type-Options" => "nosniff",
        "Content-Security-Policy" => "default-src 'none'; style-src 'unsafe-inline'; sandbox",
        "Cache-Control" => output.last_run_timestamp > 0 ? "private, max-age=3600" : "no-store",
    ], bytes)
    function serve_celloutput(request::HTTP.Request)
        query = HTTP.queryparams(HTTP.URI(request.target))
        notebook = try
            session.notebooks[UUID(query["id"])]
        catch
            return plain(404, "no such notebook\n")
        end
        cell = try
            notebook.cells_dict[UUID(query["cell"])]
        catch
            return plain(404, "no such cell\n")
        end
        output = cell.output # read once: body and time belong together
        body = output.body
        wanted = tryparse(Float64, get(query, "t", ""))
        wanted !== nothing && wanted != output.last_run_timestamp && return plain(409, "this cell has run again\n")
        mime = string(output.mime)
        if !haskey(query, "part")
            (mime in _IMAGE_MIMES && body isa Union{String,Vector{UInt8}}) || return plain(404, "this cell's output is not an image\n")
            return image(mime, body, output)
        end
        part = tryparse(Int, query["part"])
        (part !== nothing && mime == "text/html" && body isa String) || return plain(404, "no such image in this cell's output\n")
        images = _page_copy(notebook.notebook_id, cell, output).images
        1 <= part <= length(images) || return plain(404, "no such image in this cell's output\n")
        bytes = try
            Base64.base64decode(view(codeunits(body), images[part].payload))
        catch
            return plain(404, "that image cannot be read\n")
        end
        image(images[part].mime, bytes, output)
    end
    HTTP.register!(router, "GET", "/celloutput", serve_celloutput)
end
