using Test
import SpaceStation: Pluto, Notebook, ServerSession, SessionActions, Cell, update_save_run!

# A disabled cell, and everything downstream of it, does not run. It was marked "changed but not run"
# all the same: on every opening of the notebook, and still after every run, because the mark is
# cleared by running and these cells are the ones that never do. The browser then counted them as
# changes waiting to run for good, `station status` listed them as STALE, and `station run --stale`
# answered "ok (62 cells ran)" for 62 cells of which none ran, as often as it was asked.
@testset "Lazy mode: a cell that is switched off is not waiting to run" begin
    session = ServerSession()
    session.options.evaluation.workspace_use_distributed = false
    session.options.evaluation.on_code_change = "lazy"

    path = joinpath(mktempdir(), "switched_off.jl")
    let nb = Notebook([Cell("a = 1"), Cell("b = a + 1"), Cell("x = 10"), Cell("y = x + 1"), Cell("z = y + a")])
        Pluto.set_disabled(nb.cells[3], true)
        nb.path = path
        Pluto.save_notebook(nb, path)
    end

    stale_cells(nb) = filter(c -> c.stale, nb.cells)
    run_stale!(nb) = let cells = Pluto.expand_stale_ancestors(nb, stale_cells(nb))
        isempty(cells) || update_save_run!(session, nb, cells; run_async=false, save=true, auto_solve_multiple_defs=true)
        cells
    end
    # what a file edit by another program is: the file changes, and the server takes it in
    edit!(f, nb) = (write(path, f(read(path, String))); @test Pluto.update_from_file(session, nb))
    off(nb) = [i for (i, c) in pairs(nb.cells) if Pluto._api_cell_is_off(c)]

    notebook = SessionActions.open(session, path; run_async=false)

    @testset "opened for the first time: only the cells that can run are waiting" begin
        @test off(notebook) == [3, 4, 5]
        @test [c.stale for c in notebook.cells] == [true, true, false, false, false]
        @test !any(c -> c.workspace_cold, notebook.cells)
    end

    @testset "after a run nothing is waiting, and the next request has nothing to do" begin
        @test length(run_stale!(notebook)) == 2
        @test notebook.cells[2].output.body == "2"
        @test isempty(stale_cells(notebook))
        @test isempty(run_stale!(notebook))
        @test off(notebook) == [3, 4, 5]
    end

    @testset "a run that is asked for a switched-off cell leaves no mark on it" begin
        # the browser marks what it asks for as queued before the run starts (run_multiple_cells)
        notebook.cells[3].stale = notebook.cells[4].stale = true
        notebook.cells[3].queued = notebook.cells[4].queued = true
        update_save_run!(session, notebook, notebook.cells[3:4]; run_async=false, save=true)
        @test !any(c -> c.stale || c.queued || c.running, notebook.cells)
    end

    @testset "the text an agent reads says which cells are off, and does not count them as run" begin
        text = Pluto._api_notebook_text(notebook, session)
        @test occursin("cells: 5 (0 stale, 0 cold, 3 disabled)", text)
        @test Pluto._api_cell_state(notebook.cells[1]) == "fresh"
        @test Pluto._api_cell_state(notebook.cells[3]) == "DISABLED"
        @test Pluto._api_cell_state(notebook.cells[4]) == "DISABLED-UPSTREAM"
        pairs_of_3 = Dict(Pluto._api_cell_pairs(notebook.cells[3]))
        @test pairs_of_3["disabled"] && pairs_of_3["depends_on_disabled_cells"] && !pairs_of_3["stale"]
        pairs_of_4 = Dict(Pluto._api_cell_pairs(notebook.cells[4]))
        @test !pairs_of_4["disabled"] && pairs_of_4["depends_on_disabled_cells"]
    end

    @testset "changing the code of a switched-off cell leaves nothing to run" begin
        edit!(s -> replace(s, "x = 10" => "x = 11"), notebook)
        @test notebook.cells[3].code == "x = 11"
        @test isempty(stale_cells(notebook))
    end

    @testset "reopened with its outputs kept: the same" begin
        Pluto.save_output_cache(notebook)
        SessionActions.shutdown(session, notebook; async=false)
        notebook = SessionActions.open(session, path; run_async=false)
        @test notebook.cells[2].output.body == "2" # from the sidecar
        @test isempty(stale_cells(notebook))
        @test [c.workspace_cold for c in notebook.cells] == [true, true, false, false, false]
        @test off(notebook) == [3, 4, 5]
    end

    @testset "switched on in the file: it waits to run, and running it brings back what depends on it" begin
        edit!(notebook) do s
            replace(s, "# ╠═╡ disabled = true\n#=╠═╡\nx = 11\n  ╠═╡ =#" => "x = 11")
        end
        @test !Pluto.is_disabled(notebook.cells[3])
        @test stale_cells(notebook) == [notebook.cells[3]]
        run_stale!(notebook)
        @test [c.output.body for c in notebook.cells] == ["1", "2", "11", "12", "13"]
        @test isempty(stale_cells(notebook))
        @test isempty(off(notebook))
    end

    @testset "switched off in the file: that waits for a run, which takes its variables away" begin
        edit!(notebook) do s
            replace(s, "\nx = 11\n" => "\n# ╠═╡ disabled = true\n#=╠═╡\nx = 11\n  ╠═╡ =#\n")
        end
        @test Pluto.is_disabled(notebook.cells[3])
        # not applied yet: `x` is still in the workspace and its dependents still show their values
        @test stale_cells(notebook) == [notebook.cells[3]]
        run_stale!(notebook)
        @test isempty(stale_cells(notebook))
        @test off(notebook) == [3, 4, 5]
        @test isempty(run_stale!(notebook))
    end

    @testset "switched on again with the code it last ran with: its old output is not taken for a run" begin
        # The cell's execution key still matches the output it had before it was switched off, which
        # would clear the mark without running it: and its variable is gone from the workspace.
        @test notebook.cells[3].execution_key_produced == Pluto.current_execution_key(notebook.cells[3])
        edit!(notebook) do s
            replace(s, "# ╠═╡ disabled = true\n#=╠═╡\nx = 11\n  ╠═╡ =#" => "x = 11")
        end
        @test stale_cells(notebook) == [notebook.cells[3]]
        run_stale!(notebook)
        @test [c.output.body for c in notebook.cells] == ["1", "2", "11", "12", "13"]
        @test !any(c -> c.errored, notebook.cells)
        @test isempty(stale_cells(notebook))
    end

    SessionActions.shutdown(session, notebook; async=false)
end
