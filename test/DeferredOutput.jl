using Test
import HTTP
import Base64
import UUIDs: UUID, uuid1
import SpaceStation: Pluto, Notebook, ServerSession, Cell
import SpaceStation.Firebasey

# A heavy image is sent to a live page as an address, not as bytes inside the notebook's state
# (DeferredOutput.jl): the image output itself, or the images embedded in an HTML output. What is
# tested most of all is what this must NOT touch: the cell, every other kind of output, and
# everything that reads the state without being a live page.
@testset "Heavy images are sent to a page as addresses" begin
    mb(n) = n * 1_000_000
    id = uuid1()
    b64(n) = Base64.base64encode(rand(UInt8, n))
    embedded(payload; mime="image/png", q='"', before=" ", after="") = "<img$(before)src=$(q)data:$(mime);base64,$(payload)$(q)$(after)>"
    html(body) = Pluto.CellOutput(; body, mime=MIME"text/html"(), last_run_timestamp=time(), rootassignee=:fig)
    # the first bytes of a PNG file of that size, and then anything: enough for all that is read of it here
    png_bytes(w, h, n) = vcat(UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13], codeunits("IHDR"), reinterpret(UInt8, [hton(UInt32(w)), hton(UInt32(h))]), rand(UInt8, n - 24))
    png(n) = Pluto.CellOutput(; body=rand(UInt8, n), mime=MIME"image/png"(), last_run_timestamp=time())

    @testset "finding the images embedded in HTML: exactly them, and nothing that only looks like one" begin
        payload = b64(90_000)
        found(s) = Pluto._embedded_images(s)
        one = found("<p>é before</p>" * embedded(payload) * "<p>after</p>")
        @test length(one) == 1 && one[1].mime == "image/png"
        whole = "<p>é before</p>" * embedded(payload) * "<p>after</p>"
        @test String(codeunits(whole)[one[1].payload]) == payload
        @test String(codeunits(whole)[one[1].address]) == "data:image/png;base64," * payload
        @test length(found(embedded(payload; q='\''))) == 1                                   # either quote
        @test length(found(embedded(payload; before=" alt=\"x\" style='max-width: 100%' "))) == 1 # other attributes first
        @test length(found(embedded(payload; before="\n   SRC = ") |> s -> replace(s, "SRC = src=" => "src = "))) == 1 # spaces around the =
        @test found("<IMG SRC=\"data:image/JPEG;base64,$(payload)\">")[1].mime == "image/jpeg"   # any case
        @test length(found(embedded(payload) * "<br>" * embedded(payload; mime="image/svg+xml"))) == 2
        @test isempty(found(embedded(b64(10_000))))                                            # an icon stays where it is
        @test isempty(found("<a href=\"data:image/png;base64,$(payload)\">download</a>"))      # not a src
        @test isempty(found("<div data-src=\"data:image/png;base64,$(payload)\"></div>"))      # not THE src
        @test isempty(found("<video src=\"data:image/png;base64,$(payload)\"></video>"))       # not an img
        @test isempty(found("<img src=\"data:image/png;base64,$(payload)"))                    # never closed
        @test isempty(found("<img src=\"data:image/png;base64,$(payload) trailing\">"))        # not only base64
        @test isempty(found("<img src=\"data:image/png,$(payload)\">"))                        # not base64 at all
        @test isempty(found("<img src=\"data:image/x-evil;base64,$(payload)\">"))              # a type that is not served
        @test isempty(found("<p>src=\"data:image/png;base64,$(payload)\"</p>"))                # text, not a tag
        @test isempty(found("<img alt=\"a > b\"><p src=\"data:image/png;base64,$(payload)\">")) # the tag it is in is a <p>
        @test isempty(found("data:image/")) && isempty(found(""))
        # what PlutoUI's LocalResource writes, letter for letter (PlutoUI 0.7.84)
        local_resource = "<img controls='' src='data:image/png;base64,$(payload)' type='image/png' style='max-width: 100%;'></img>"
        @test length(found(local_resource)) == 1 && found(local_resource)[1].said == "<img controls='' src='' type='image/png' style='max-width: 100%;'>"
    end

    @testset "the size of an image, so that the page can make room for it" begin
        @test Pluto._png_size(png_bytes(3756, 3852, 100)) == (3756, 3852)
        @test Pluto._png_size(rand(UInt8, 100)) === nothing
        @test Pluto._png_size(UInt8[0x89, 0x50]) === nothing
        @test Pluto._png_size(png_bytes(0, 10, 100)) === nothing
        said(tag) = Pluto._author_sized(tag)
        @test !said("<img controls='' src='' type='image/png' style='max-width: 100%;'>")   # how wide it may get is not how large it is
        @test !said("<img src=\"\" alt=\"the width of a beam\">")
        @test said("<img src='' width='200'>") && said("<img HEIGHT=3 src=''>")
        @test said("<img src='' style='width: 50%'>") && said("<img src=\"\" style=\"max-width:100%; max-height: 400px\">")
        c = Cell("x")
        sent(output) = (c.output = output; Pluto.page_output(id, c))
        figure = Base64.base64encode(png_bytes(3756, 3852, mb(2)))
        # as LocalResource writes it: the image gets its shape, and may wait until it is near the screen
        @test sent(html("<img controls='' src='data:image/png;base64,$(figure)' type='image/png' style='max-width: 100%;'></img>")).body ==
              "<img controls='' src='./celloutput?id=$(id)&cell=$(c.cell_id)&t=$(c.output.last_run_timestamp)&part=1' loading=\"lazy\" decoding=\"async\" width=\"3756\" height=\"3852\" data-pluto-sized type='image/png' style='max-width: 100%;'></img>"
        # an author who said how large it is, or when it is to load, is not contradicted
        @test !occursin("data-pluto-sized", sent(html("<img src='data:image/png;base64,$(figure)' width='200'>")).body)
        @test !occursin("data-pluto-sized", sent(html("<img style=\"height: 10em\" src='data:image/png;base64,$(figure)'>")).body)
        @test sent(html("<img loading=\"eager\" src='data:image/png;base64,$(figure)'>")).body |> b -> count("loading=", b) == 1 && occursin("data-pluto-sized", b)
        # an image whose size is not read (not a PNG) is still sent by address
        @test sent(html(embedded(b64(mb(2)); mime="image/jpeg"))).body |> b -> occursin("loading=\"lazy\"", b) && !occursin("width=", b)
        i = sent(Pluto.CellOutput(; body=png_bytes(800, 600, mb(2)), mime=MIME"image/png"(), last_run_timestamp=time()))
        @test i isa Pluto.ImageByAddress && (i.width, i.height) == (800, 600)
        @test sent(png(mb(2))) |> i -> (i.width, i.height) == (0, 0)                          # bytes that are no PNG: no size, still an address
    end

    @testset "which outputs a page is sent differently" begin
        c = Cell("x")
        sent(output) = (c.output = output; Pluto.page_output(id, c))
        big = b64(mb(2))
        @test sent(Pluto.CellOutput(; body="2")) === c.output                               # an ordinary output: the very same object
        @test sent(html("<p>" * "a"^mb(2) * "</p>")) === c.output                            # heavy, with no image in it
        @test sent(html(embedded(b64(700_000)))) === c.output                                # under the line as a whole
        # HTML with a heavy image: the same HTML, the image by address, and the browser told it may wait
        s = sent(html("<h2>Figure</h2>" * embedded(big; before=" style=\"max-width: 100%\" ", after=" alt=\"fig\"") * "<p>caption</p>"))
        @test s isa Pluto.CellOutput && s !== c.output
        @test s.body == "<h2>Figure</h2><img style=\"max-width: 100%\" src=\"./celloutput?id=$(id)&cell=$(c.cell_id)&t=$(c.output.last_run_timestamp)&part=1\" loading=\"lazy\" decoding=\"async\" alt=\"fig\"><p>caption</p>"
        @test (s.mime, s.rootassignee, s.last_run_timestamp, s.persist_js_state, s.has_pluto_hook_features) == (c.output.mime, :fig, c.output.last_run_timestamp, false, false)
        @test sent(html(embedded(big) * embedded(b64(mb(1)); q='\''))).body |> b -> occursin("&part=1\"", b) && occursin("&part=2'", b) && !occursin("base64", b)
        # an image output: its address in place of its bytes
        i = sent(png(mb(2)))
        @test i isa Pluto.ImageByAddress && i.body_is_address
        @test i.body == "./celloutput?id=$(id)&cell=$(c.cell_id)&t=$(c.output.last_run_timestamp)"
        @test sent(Pluto.CellOutput(; body="<svg>" * "a"^mb(2) * "</svg>", mime=MIME"image/svg+xml"())) isa Pluto.ImageByAddress
        @test sent(png(mb(1) - 1)) === c.output
        # HTML that runs anything, or that other cells wait for, is sent whole, as ever
        for active in ("<script>let x = 1</script>", "<SCRIPT type=module>1</SCRIPT>", "<bond def=\"x\"><input type=range></bond>", "<iframe src=\"x\"></iframe>", "<img src=x onerror=\"alert(1)\">")
            @test sent(html(embedded(big) * active)) === c.output
        end
        @test sent(html("<!DOCTYPE html><html><body>" * embedded(big) * "</body></html>")) === c.output   # a whole page: Pluto draws it in a frame
        @test sent(html("  <html>" * embedded(big) * "</html>")) === c.output
        # and so is everything that is not an image or HTML
        @test sent(Pluto.CellOutput(; body="a"^mb(2), mime=MIME"text/plain"())) === c.output
        @test sent(Pluto.CellOutput(; body=Dict{Symbol,Any}(:msg => "a"^mb(2)), mime=MIME"application/vnd.pluto.stacktrace+object"())) === c.output
        @test sent(Pluto.CellOutput(; body=Dict{Symbol,Any}(:elements => Any[(1, embedded(big))]), mime=MIME"application/vnd.pluto.tree+object"())) === c.output
        # the answer is remembered for an output, and asked again for a new one
        c.output = html(embedded(big))
        @test Pluto.page_output(id, c) === Pluto.page_output(id, c)
        c.output = html(embedded(big) * "<script>1</script>")
        @test Pluto.page_output(id, c) === c.output
    end

    nb = Notebook([Cell("a = 1"), Cell("fig1"), Cell("fig2"), Cell("widget")])
    image_bytes = rand(UInt8, mb(2))
    nb.cells[1].output = Pluto.CellOutput(; body="1", last_run_timestamp=time())
    nb.cells[2].output = html("<p>figure</p>" * embedded(Base64.base64encode(image_bytes); before=" style='max-width:100%' "))
    nb.cells[3].output = png(mb(2))
    nb.cells[4].output = html(embedded(b64(mb(2))) * "<bond def=\"x\"><input></bond>")
    outputs(state) = Dict(c.cell_id => Dict(state["cell_results"][c.cell_id]["output"]) for c in nb.cells)

    @testset "the cell, and everyone who is not a live page, has the whole output" begin
        before = [c.output for c in nb.cells]
        whole = outputs(Pluto.notebook_to_js(nb))                    # what an export and a state file are made from
        page = outputs(Pluto.notebook_to_js(nb; for_page=true))
        @test all(c.output === o for (c, o) in zip(nb.cells, before))
        @test all(whole[c.cell_id]["body"] === c.output.body for c in nb.cells)
        @test !any(haskey(whole[c.cell_id], "body_is_address") for c in nb.cells)    # an export is what it was, key for key
        @test page[nb.cells[1].cell_id] == whole[nb.cells[1].cell_id]
        @test page[nb.cells[4].cell_id] == whole[nb.cells[4].cell_id]              # the widget: whole
        @test keys(page[nb.cells[2].cell_id]) == keys(whole[nb.cells[2].cell_id])  # HTML stays an ordinary output
        @test sizeof(page[nb.cells[2].cell_id]["body"]) < 400 && occursin("<p>figure</p><img style='max-width:100%' src=\"./celloutput?", page[nb.cells[2].cell_id]["body"])
        @test page[nb.cells[3].cell_id]["body_is_address"] === true && startswith(page[nb.cells[3].cell_id]["body"], "./celloutput?id=$(nb.notebook_id)&cell=$(nb.cells[3].cell_id)&t=")
        for i in (2, 3)
            @test page[nb.cells[i].cell_id]["last_run_timestamp"] == nb.cells[i].output.last_run_timestamp
            @test page[nb.cells[i].cell_id]["mime"] == nb.cells[i].output.mime
        end
        # what `station` and the output cache read is the cell
        @test Dict(Pluto._api_cell_pairs(nb.cells[2]))["output_bytes"] == sizeof(nb.cells[2].output.body)
        @test Pluto._output_to_dict(nb.cells[3].output)["body"] === nb.cells[3].output.body
        # what the page is told it will download leaves out what it is sent an address for
        @test Pluto.output_bytes(nb.cells) > mb(6) && sizeof(nb.cells[4].output.body) <= Pluto.page_bytes(nb) < sizeof(nb.cells[4].output.body) + 1000
        # the state a page is sent survives the trip, and is small
        packed = Pluto.pack(Pluto.notebook_to_js(nb; for_page=true))
        @test sizeof(packed) < sizeof(nb.cells[4].output.body) + 20_000
        @test Pluto.unpack(packed)["cell_results"][string(nb.cells[3].cell_id)]["output"]["body_is_address"] === true
    end

    @testset "nothing is sent again when nothing changed, and one cell's run is one cell's change" begin
        first_state = Pluto.notebook_to_js(nb; for_page=true)
        @test isempty(Firebasey.diff(first_state, Pluto.notebook_to_js(nb; for_page=true)))
        old = nb.cells[2].output
        nb.cells[2].output = html(embedded(b64(mb(1))))
        patches = Firebasey.diff(first_state, Pluto.notebook_to_js(nb; for_page=true))
        @test !isempty(patches)
        @test all(p -> p.path[1:2] == ["cell_results", nb.cells[2].cell_id], patches)
        nb.cells[2].output = old
        # a light notebook is sent exactly what it was sent before
        light = Notebook([Cell("a = 1"), Cell("b = 2")])
        light.cells[1].output = Pluto.CellOutput(; body="1")
        light.cells[2].output = html(embedded(b64(50_000)))
        @test isempty(Firebasey.diff(Pluto.notebook_to_js(light), Pluto.notebook_to_js(light; for_page=true)))
        @test Pluto.unpack(Pluto.pack(Pluto.notebook_to_js(light)))["cell_results"] == Pluto.unpack(Pluto.pack(Pluto.notebook_to_js(light; for_page=true)))["cell_results"]
    end

    @testset "it can be turned off" begin
        withenv("SPACESTATION_DEFER_HEAVY_OUTPUTS" => "0") do
            page = outputs(Pluto.notebook_to_js(nb; for_page=true))
            @test all(page[c.cell_id]["body"] === c.output.body for c in nb.cells)
            @test Pluto.page_bytes(nb) == Pluto.output_bytes(nb.cells)
        end
    end

    @testset "the image, asked for by the browser" begin
        session = ServerSession(; options=Pluto.Configuration.from_flat_kwargs(; port_hint=2481, launch_browser=false,
            require_secret_for_access=false, require_secret_for_open_links=false, workspace_use_distributed=false))
        session.notebooks[nb.notebook_id] = nb
        server = Pluto.run!(session)
        base = "http://127.0.0.1:$(session.options.server.port)"
        get(address) = HTTP.get("$base/" * lstrip(address, ['.', '/']); retry=false, status_exception=false, cookies=false, connect_timeout=5, readtimeout=30)
        try
            # the addresses a page is sent are the ones that are asked here, letter for letter
            page = outputs(Pluto.notebook_to_js(nb; for_page=true))
            in_html = match(r"src=\"([^\"]+)\"", page[nb.cells[2].cell_id]["body"]).captures[1]
            r = get(in_html)
            @test r.status == 200 && r.body == image_bytes                              # the very bytes that were embedded
            @test HTTP.header(r, "Content-Type") == "image/png"
            @test HTTP.header(r, "X-Content-Type-Options") == "nosniff"
            @test occursin("sandbox", HTTP.header(r, "Content-Security-Policy"))
            r = get(page[nb.cells[3].cell_id]["body"])
            @test r.status == 200 && r.body == nb.cells[3].output.body && HTTP.header(r, "Content-Type") == "image/png"
            # never anything but an image: not the HTML of an output, not the body of any other kind
            of(cell; t=cell.output.last_run_timestamp, part="") = "celloutput?id=$(nb.notebook_id)&cell=$(cell.cell_id)&t=$(t)$(part)"
            @test get(of(nb.cells[2])).status == 404
            @test get(of(nb.cells[1])).status == 404
            @test get(of(nb.cells[4])).status == 404
            @test get(of(nb.cells[4]; part="&part=1")).status == 404                    # the widget's image was never taken out
            @test get(of(nb.cells[2]; part="&part=2")).status == 404
            @test get(of(nb.cells[2]; part="&part=0")).status == 404
            @test get(of(nb.cells[2]; part="&part=x")).status == 404
            @test get(of(nb.cells[3]; part="&part=1")).status == 404
            # the output the page was told about is no longer the cell's: it is told so, and gets nothing
            @test get(of(nb.cells[3]; t=nb.cells[3].output.last_run_timestamp - 1)).status == 409
            @test get("celloutput?id=$(nb.notebook_id)&cell=$(uuid1())&t=0").status == 404
            @test get("celloutput?id=$(uuid1())&cell=$(nb.cells[2].cell_id)&t=0").status == 404
            @test get("celloutput?cell=nonsense").status == 404
        finally
            close(server)
        end
    end
end
