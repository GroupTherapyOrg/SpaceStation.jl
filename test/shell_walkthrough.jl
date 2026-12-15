# Starts a hub the way the `spacestation` command does, and walks through it in a real browser
# (test/frontend/walkthrough/walkthrough.mjs): the launcher, the folder browser, a workspace's file
# tree, a text file, a notebook that runs, a terminal. Screenshots and a report land in
# test/frontend/artifacts. The same walk on every system; what it is for is the systems nobody sits
# in front of.
import SpaceStation

port = parse(Int, get(ENV, "WALKTHROUGH_PORT", "2468"))
# a folder as a user has one: capitals and small letters, a space, a notebook, a script, text
workspace = joinpath(realpath(mktempdir()), "My Project") # (realpath: the long name, where the system has a short one too)
mkpath(joinpath(workspace, "Papers", "drafts"))
mkpath(joinpath(workspace, "cluster"))
mkpath(joinpath(workspace, "results 2026"))
write(joinpath(workspace, "README.md"), "# My Project\n\nA line.\n")
write(joinpath(workspace, "notes.txt"), "first line\r\nsecond line\r\n") # as an editor on Windows saves it
write(joinpath(workspace, "fatou.jl"), "println(\"a plain script\")\n")
write(joinpath(workspace, "Project.toml"), "name = \"MyProject\"\n")
write(joinpath(workspace, "hello.jl"), """
### A Pluto.jl notebook ###
# v0.20.4

using Markdown
using InteractiveUtils

# ╔═╡ 3f1c2a10-0000-4000-8000-000000000001
answer = 20 + 22

# ╔═╡ 3f1c2a10-0000-4000-8000-000000000002
where = Sys.iswindows() ? "windows" : "unix"

# ╔═╡ Cell order:
# ╠═3f1c2a10-0000-4000-8000-000000000001
# ╠═3f1c2a10-0000-4000-8000-000000000002
""")

# Viewer fixtures inside `results 2026` (leaves the root listing untouched and tests spaces in paths)
vdir = joinpath(workspace, "results 2026")
write(joinpath(vdir, "paper.pdf"), Vector{UInt8}(
    "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n" *
    "2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj\n" *
    "3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]>>endobj\n" *
    "xref\n0 4\n0000000000 65535 f \n0000000009 00000 n \n0000000056 00000 n \n0000000109 00000 n \n" *
    "trailer<</Size 4/Root 1 0 R>>\nstartxref\n175\n%%EOF\n"
))
# Valid 1x1 RGBA PNG (68 bytes)
write(joinpath(vdir, "figure.png"), UInt8[
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
    0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4, 0x89,
    0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54,
    0x78, 0x9c, 0x63, 0x60, 0xf8, 0xcf, 0xc0, 0xf0, 0x1f, 0x00, 0x05, 0x00, 0x01, 0xff, 0x89, 0x99, 0x3d, 0x1d,
    0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
])
write(joinpath(vdir, "diagram.svg"), "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"120\" height=\"60\"><rect width=\"120\" height=\"60\" fill=\"#38bdf8\"/></svg>\n")
write(joinpath(vdir, "metrics.csv"), "model,score,notes\nalpha,9.5,\"fast, clean\"\nbeta,2.1,baseline\ngamma,14.0,top\ndelta,4.2,mid\n")
write(joinpath(vdir, "report.md"), "# Viewer Report\n\n![Figure](./figure.png)\n\n| Key | Val |\n| --- | --- |\n| a | 1 |\n\n```julia\nx = 1 + 1\n```\n")
write(joinpath(vdir, "chart.html"), "<!doctype html><html><body><p id=\"out\">init</p><script>let blocked=false;try{void window.parent.document.cookie}catch(e){blocked=true}document.getElementById('out').textContent='ok:'+blocked</script></body></html>\n")
write(joinpath(vdir, "config.json"), "{\"name\":\"SpaceStation\",\"viewers\":[\"pdf\",\"png\",\"csv\"],\"zeroDeps\":true}\n")
write(joinpath(vdir, "blob.bin"), UInt8[0x89, 0x00, 0xff, 0xfe, 0x80, 0x81, 0x01, 0x02])

options = SpaceStation.Configuration.from_flat_kwargs(; port, hub=true, launch_browser=false)
session = SpaceStation.ServerSession(; options)
server = SpaceStation.run!(session)

dir = joinpath(@__DIR__, "frontend")
shots = joinpath(dir, "artifacts")
mkpath(shots)
node = Sys.iswindows() ? "node.exe" : "node"
p = cd(dir) do
    # the julia that runs this, by its full path: a step runs a script in the terminal, whose shell may not have it on its PATH
    walk = addenv(`$node walkthrough/walkthrough.mjs http://localhost:$port/ $(session.secret) $workspace $shots`,
        "WALKTHROUGH_JULIA" => joinpath(Sys.BINDIR, Base.julia_exename()))
    run(ignorestatus(walk))
end
close(server)
exit(p.exitcode)
