using Test
import SpaceStation: Pluto, Notebook, ServerSession, Cell

# Every cell's output is sent to a page before it shows the first cell, as one message. A notebook
# whose 34 figure cells each embedded a 10 to 17 MB image came to 290 MB: its page stayed on
# "Loading cells..." and nothing, anywhere, said why. The weight of the outputs is now known and
# said: to the page before it asks for the state, and to an agent by `station status` and `run`.
@testset "Heavy outputs are measured and said" begin
    session = ServerSession()
    session.options.evaluation.on_code_change = "lazy"
    figure(mb) = Pluto.CellOutput(; body="<img src=\"data:image/png;base64," * "A"^(mb * 1_000_000) * "\">", mime=MIME"text/html"())

    @testset "the size of an output, without serialising it" begin
        @test Pluto._shown_bytes(nothing) == 0
        @test Pluto._shown_bytes("héllo") == 6
        @test Pluto._shown_bytes(rand(UInt8, 1234)) == 1234
        @test Pluto._shown_bytes(zeros(Float64, 10)) == 80
        # a tree view (what a Dict or a Vector shows as) is nested dicts, tuples and arrays
        tree = Dict{Symbol,Any}(:type => :Array, :elements => Any[(1, Dict{Symbol,Any}(:body => "x"^1000, :mime => MIME"text/plain"())), (2, "y"^500)])
        @test 1500 <= Pluto._shown_bytes(tree) <= 1700
        c = Cell("1 + 1")
        @test Pluto.output_bytes(c) == 0
        c.output = figure(3)
        c.published_objects["a"] = rand(UInt8, 500_000)
        @test 3_500_000 <= Pluto.output_bytes(c) <= 3_500_100
        @test Pluto.human_bytes(512) == "512 B"
        @test Pluto.human_bytes(850_400) == "850 KB"
        @test Pluto.human_bytes(12_940_000) == "12.9 MB"
        @test Pluto.human_bytes(292_300_000) == "292 MB"
    end

    @testset "a light notebook: the size is there for whoever asks, and nothing is said" begin
        nb = Notebook([Cell("a = 1"), Cell("b = 2")])
        nb.cells[1].output = Pluto.CellOutput(; body="1")
        nb.cells[2].output = figure(2) # one image of 2 MB is marked on its own line, and is no reason for a warning
        @test Pluto._api_heavy_outputs_note(nb) == ""
        text = Pluto._api_notebook_text(nb, session)
        @test !occursin("outputs:", text)
        @test occursin("[2.0 MB]", text)
        @test count("MB]", text) == 1
        @test occursin("\"output_bytes\":", Pluto._api_notebook_json(nb, session))
        @test Dict(Pluto._api_cell_pairs(nb.cells[1]))["output_bytes"] == 1
        @test Pluto.output_bytes(nb.cells) == Pluto.output_bytes(nb.cells[1]) + Pluto.output_bytes(nb.cells[2])
    end

    @testset "a heavy notebook: how much, how many cells, and which one to look at first" begin
        nb = Notebook([Cell("f$i = figure($i)") for i in 1:4])
        nb.cells[1].output = figure(6)
        nb.cells[2].output = figure(9)
        nb.cells[3].output = figure(7)
        nb.cells[4].output = Pluto.CellOutput(; body="small")
        @test Pluto.output_bytes(nb.cells) >= Pluto.HEAVY_NOTEBOOK_BYTES
        note = Pluto._api_heavy_outputs_note(nb)
        @test startswith(note, "outputs: 22.0 MB (3 cells over 1 MB, the largest $(nb.cells[2].cell_id) at 9.0 MB)")
        @test occursin("station guide run", note)
        text = Pluto._api_notebook_text(nb, session)
        @test occursin("\n" * note * "\n", text)
        @test count("MB]", text) == 3
        # one heavy cell is "1 cell", and an output just under the line is not named
        nb.cells[1].output = figure(22); nb.cells[2].output = nb.cells[3].output = Pluto.CellOutput(; body="x"^999_000)
        @test occursin("(1 cell over 1 MB,", Pluto._api_heavy_outputs_note(nb))
    end

    @testset "the guide tells an agent, before it makes one" begin
        @test occursin("Keep outputs light", Pluto.AGENT_GUIDE["run"])
    end
end
