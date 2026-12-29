<div align="center">

<h1 align="center">
<img src="frontend/img/spacestation.svg" width="26" alt="">
&nbsp;SpaceStation.jl
</h1>

### A workspace for Pluto notebooks, for people and coding agents.

[Pluto.jl](https://github.com/fonsp/Pluto.jl) gives you a reactive notebook.
**SpaceStation gives you the space around it:** folders as workspaces, notebooks and files in tabs,
a real terminal, workspaces on other machines over SSH, outputs that survive restarts, and a live
session that a coding agent can share with you. The notebook editor is Pluto's, unmodified.

<br>

<img src="assets/screenshots/hero.webp" width="920" alt="A SpaceStation workspace in light mode: the file tree on the left, a notebook with a slider and a plot open in a tab beside two other tabs, and a dark terminal docked below">

</div>

## Get started

You need [Julia](https://julialang.org/install/) 1.12 or newer.

**1. Install it** (once):

```sh
julia -e 'import Pkg; Pkg.Apps.add("SpaceStation")'
```

This puts two commands in `~/.julia/bin`: `spacestation` and `station`. If that folder is not
on your `PATH`, Julia says so and names the folder to add.

**2. Run it:**

```sh
spacestation
```

Your browser opens the launcher. Pick a folder and it opens as a workspace in a new tab. (If the
tab does not appear, allow pop-ups for `localhost`.)

**3. Update it** whenever you like:

```sh
julia -e 'import Pkg; Pkg.Apps.update("SpaceStation")'
```

| Command | What it does |
|---|---|
| `spacestation` | Open the launcher |
| `spacestation ~/project` | Open that folder as a workspace |
| `spacestation notebook.jl` | Open a single notebook |
| `spacestation --port 4000` | Use a port other than 1234 |
| `spacestation --no-browser` | Print the address instead of opening a browser |
| `spacestation --autorun` | Classic Pluto reactivity instead of [lazy mode](#you-and-an-agent-on-one-live-notebook) |
| `spacestation --help` | Everything else |

<details>
<summary>Other ways to install and run</summary>

<br>

- **From the Julia REPL, or on Julia 1.10 and 1.11** (which have no apps): `import Pkg; Pkg.add("SpaceStation")`, then
  `import SpaceStation; SpaceStation.run()`. It is the command, from Julia, and starts the same thing:
  `SpaceStation.run("~/project")`, `SpaceStation.run("notebook.jl")`, with `port=1234`,
  `on_code_change="autorun"`, `launch_browser=false`. Ctrl-C stops it.
- **One server in your own process**, with every `Pluto.run` keyword (for tests, Docker, a program that
  embeds a server): `SpaceStation.run_server(; kwargs...)`.
- **The development version:** `Pkg.Apps.add(url="https://github.com/GroupTherapyOrg/SpaceStation.jl")`.
- **Remove it:** `Pkg.Apps.rm("SpaceStation")`.

</details>

> To try everything below on a ready-made folder, open the
> **[spacestation-demo](https://github.com/GroupTherapyOrg/spacestation-demo)** workspace.

---

## What you get

Everything here is something plain Pluto does not have. The notebook engine, the editor, reactivity,
`@bind`, package management and the `.jl` file format are all Pluto's, and notebooks stay
compatible in both directions.

| | |
|---|---|
| [One launcher for every workspace](#one-launcher-for-every-workspace) | [A folder is a workspace](#a-folder-is-a-workspace) |
| [A real terminal](#a-real-terminal) | [Workspaces on other machines](#workspaces-on-other-machines) |
| [You and an agent on one live notebook](#you-and-an-agent-on-one-live-notebook) | [Outputs that survive restarts](#outputs-that-survive-restarts) |

### One launcher for every workspace

The launcher is the page you start from and come back to. It shows the workspaces that are
running, lets you browse to a folder or paste a path, and lists the hosts in your `~/.ssh/config`.
Each workspace opens in its own browser tab, and the launcher stays where it is, so you can have
several open at once: on this computer and on others.

<table>
<tr>
<td width="50%"><img src="assets/screenshots/launcher-light.webp" alt="The launcher in light mode: two running workspaces, one on this computer and one on a remote host, a folder browser, and the list of remote hosts with one connected"></td>
<td width="50%"><img src="assets/screenshots/launcher-dark.webp" alt="The same launcher in dark mode"></td>
</tr>
</table>

Light and dark follow your system, or pick one with the switch at the top right.

### A folder is a workspace

The folder's files are the sidebar. Notebooks open as tabs, each one the Pluto editor. Other files
open as tabs too, in a plain editor: Julia scripts, Markdown, CSV, TOML. From the tree you can add
files and folders, rename, delete and copy paths.

Closing a tab does not stop a notebook. It stays in the **Running** list until you stop it there.
The sidebar hides with one click when you want the whole window for the notebook.

<div align="center">
<img src="assets/screenshots/files.webp" width="900" alt="Dark mode: a Julia script open in an editor tab beside a notebook, a CSV file and a Markdown file, with the file tree's menu open: Open, Rename, Copy path, Copy relative path, Delete">
</div>

### A real terminal

A shell on the machine the workspace runs on: your login shell on macOS and Linux, PowerShell on
Windows. Open as many as you need, and put them at the bottom, at the right, or in a tab. A
terminal has its own light or dark setting, so a light page can keep a dark terminal.

Terminals belong to the server, not to the page. Reload the page or close the browser and they
keep running, with their scrollback, until you close them or stop SpaceStation.

The button beside the terminal's `+` starts a terminal with a coding agent in it (Claude Code,
Codex, Antigravity, or one of your own) that already knows where it is: see
[Agents](#agents-in-the-terminal). A notebook's menu can also open a terminal in that notebook's
own package environment.

<div align="center">
<img src="assets/screenshots/terminal.webp" width="900" alt="A notebook in light mode with a dark terminal docked at its right, where a Julia script from the workspace has just been run">
</div>

<div align="center">
<img src="assets/screenshots/terminal-tab.webp" width="900" alt="Dark mode, file tree hidden: the terminal as a tab beside a notebook and a script, with a Julia session running in it">
</div>

### Workspaces on other machines

Click a host from your `~/.ssh/config`. SpaceStation connects, installs itself there the first
time, and from then on that machine's folders open like local ones: in the same launcher, at the
same address on your computer, next to your local workspaces. The files, the notebook processes
and the terminals are all on the remote machine.

<div align="center">
<img src="assets/screenshots/remote.webp" width="900" alt="Dark mode: a workspace on the host gpu-node-07, named at the top of the sidebar, with a notebook that plots a damped wave and a terminal on that host docked below">
</div>

```mermaid
flowchart LR
    B["Your browser<br/>localhost:1234"] --> H["SpaceStation<br/>on your computer"]
    H --> L["Local workspaces"]
    H -- "one SSH tunnel per host" --> R["SpaceStation<br/>on the remote host"]
    R --> W["Its workspaces:<br/>files, notebooks, terminals"]
```

What it needs:

- **SSH keys.** `ssh <host>` must work without asking for a password. Hosts behind a `ProxyJump`
  are fine.
- **Julia on the remote host.** [juliaup](https://github.com/JuliaLang/juliaup) is the easy way.

There are no ports to forward by hand. The tunnel is opened for you and reopened if the connection
drops. What runs on the remote host keeps running when your laptop sleeps or disconnects, and it
is there when you connect again.

### You and an agent on one live notebook

SpaceStation's default is **lazy mode**: editing a cell, in the browser or in the file on disk,
marks it **stale** instead of running it. That is what lets a person in the browser and a coding
agent in a terminal work on the same running notebook.

**1. An edit is staged.** The agent changes the `.jl` file with its ordinary file tools. Within a
second the cell turns amber in your browser, still showing its old output. Nothing has run.

<div align="center">
<img src="assets/screenshots/lazy-stale.webp" width="900" alt="Light mode with a light terminal at the right and the file tree hidden. A notebook cell is outlined in amber: its code says 26 and its output still says 20. In the terminal, pluto-collab status reports 1 stale cell">
</div>

**2. A run applies it.** `run --stale` runs the stale cells, and what depends on them follows
through Pluto's reactivity. You watch it happen in the browser.

<div align="center">
<img src="assets/screenshots/lazy-ran.webp" width="900" alt="The same view after station run --stale: the cell and the cells that depend on it show their new values, and the terminal reports that it ran">
</div>

### Agents in the terminal

SpaceStation is a notebook environment that agents work in, not an agent with notebooks attached:
the agent's home is the terminal, in the program you already use for it, and the notebook stays
the thing you look at. There is nothing to set up. No MCP server, no plugin, and no file written
into your project.

**Start one.** The agent button of the terminal lists Claude Code, Codex and Antigravity.
Picking one opens a terminal and types `station claude` (or
`codex`, `agy`), which you can also type yourself in any terminal of the workspace. The agent
starts with a dozen lines in its instructions that say where it is and name one command,
`station`. When it ends you have your shell back.

**What it can do,** all through `station`, which is on the `PATH` of every terminal of a workspace:

```sh
station context                     # what you are looking at: the notebook in front, the cell your cursor is in
station new analysis.jl             # a new notebook, opened in your browser
station open notes.md               # any file, as a tab in your browser
station show nb.jl --cell <id>      # bring a cell in front of you
station check nb.jl                 # is the file still a notebook that opens and can run? runs nothing
station status nb.jl                # each cell: stale, cold, errored, or its output
station run    nb.jl --stale        # run what is out of date; exit code 1 if a cell errors
station output nb.jl --cell <id>    # one cell's full output (figure: its image, as a file; --png for a PNG)
station guide                       # what an agent reads when it needs to know more
```

So "make me a notebook that…" ends with the notebook open and run in front of you, and "fix this
cell" means the cell your cursor is in. What an agent needs to know about notebooks (how the file
is laid out, how Pluto differs from a script) is in `station guide`, which it reads when it needs
it. It says how things work here and nothing about how you want your notebooks written: your own
instructions decide that.

**Any other agent** only has to be told to run `station guide`. To put one of your own in the
menu, give it a line in `~/.config/spacestation/agents`:

```
# id | name | how it is started   ({brief} is the file that holds the instructions)
aider | Aider | aider --read {brief}
```

**Permissions.** An agent asks you before it runs things, in its own way, and SpaceStation leaves
that alone with two exceptions, both so that an agent that only looks is not stopped at every look:

- Claude Code may run the `station` commands that read and show (`context`, `status`, `check`,
  `open`, …) without asking. `station run`, and everything that is not `station`, it asks for as
  it always does.
- Codex runs commands in a sandbox without network, which keeps `station` from reaching the
  workspace's server on your own machine. A Codex started through `station` has that one address
  (127.0.0.1) added to its sandbox, for that session. Not the internet, and your files are as
  protected as they were. `STATION_CODEX_SANDBOX=keep` leaves its sandbox as it is.

One thing to know: what a notebook runs, runs in the notebook's own process, which is not inside
any agent's sandbox. An agent that may run `station run` can run code on your machine through a
notebook. That is what working on a live notebook means; if you do not want it, do not allow
`station run`.

On Windows `station` is the same command without bash (it starts Julia each time, so it is slower).

**[COLLAB.md](COLLAB.md)** has the details and the HTTP API underneath.

### Outputs that survive restarts

Every notebook is two files: the `.jl`, which is your code and is exactly what Pluto writes, and a
`<notebook>.jl.pluto-cache.toml` beside it that holds each cell's output. Open a notebook after a
restart and its outputs are back at once, without running anything. Plain Pluto runs the whole
notebook again.

A stored output is only used while the cell's code, and the results it depends on, are unchanged.
Cells that should never be reused (random numbers, the clock, files) opt out with
`always_stale = true`. The cache is plain TOML that any tool can read, and it is safe to delete.

<div align="center">
<img src="assets/screenshots/sidecar.webp" width="900" alt="Dark mode: a notebook's .pluto-cache.toml file open in a tab with the file tree hidden: for each cell an execution key, a result hash, the run time and the stored output">
</div>

---

## Where it runs

- **Systems:** macOS, Linux and Windows. A browser walkthrough of the app runs on all three in CI.
- **Browsers:** Chrome and other Chromium browsers, and Firefox. Safari has not been checked with
  a workspace on a remote host.

## Relationship to Pluto.jl

SpaceStation is a friendly fork of [Pluto.jl](https://github.com/fonsp/Pluto.jl). The notebook engine,
editor, file format and reactivity are Pluto's, and notebooks remain fully compatible in both
directions. For everything about notebooks themselves (reactivity, `@bind`, packages, exporting),
see the [Pluto documentation](https://plutojl.org/). 🎈

SpaceStation adds the space around the notebooks: workspaces, tabs, terminals, remote hosts,
stored outputs, and working alongside an agent. `--autorun` gives you classic Pluto reactivity
whenever you want it.

**SpaceStation is developed and owned by Dale Black / [GroupTherapyOrg](https://github.com/GroupTherapyOrg).
It is an independent fork and is NOT developed, maintained, or endorsed by the Pluto.jl team.** Please
direct SpaceStation questions, issues, and feedback to this repository, not to the Pluto developers.

## Status

⚠️ **Early and experimental.** SpaceStation is under active development by a small team; expect rough
edges and breaking changes. Issues and ideas are welcome on this repo.

## AI disclosure

Much of SpaceStation's code is written with AI assistance (Claude). Commits are co-authored accordingly.

## License

MIT — see [LICENSE](LICENSE). SpaceStation is developed and owned by Dale Black / GroupTherapyOrg.
It builds on **Pluto.jl** (© the Pluto.jl authors — Fons van der Plas and contributors, MIT), which
retains its own copyright; the original Pluto license is preserved in [LICENSE](LICENSE).
