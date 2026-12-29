# Changelog

## [0.13.2](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.13.1...v0.13.2) (2026-12-28)

**Recommended update:** this release has the two security fixes of Pluto.jl v1.1.2. Restart SpaceStation, and the workspaces that are open in it, after you update.

### Bug Fixes

* security: a website could run code on your computer while a workspace was open ([GHSA-p226-m7xj-f8p7](https://github.com/JuliaPluto/Pluto.jl/security/advisories/GHSA-p226-m7xj-f8p7))
  * `/sample/` did not ask for the secret when the address ended in `.json`, `.js`, `.png` or the like, and the file name could contain `..`. The server of each workspace had this problem. The hub did not: it opens no notebooks itself
  * `/sample/` now always asks for the secret, and only opens the notebooks that come with SpaceStation
* security: on Windows, a website could read some files from your computer while SpaceStation was open ([GHSA-w33j-7vcp-p2gj](https://github.com/JuliaPluto/Pluto.jl/security/advisories/GHSA-w33j-7vcp-p2gj))
* `station check` works in a terminal outside a workspace while a hub is running ([#168](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/168))
  * it asked the hub, which does not read notebooks and refused. It now asks the server of the workspace the file is in, or else another workspace's server. When only a hub is running, it says to open the notebook's folder

### Features

* merges upstream Pluto.jl v1.1.2 (from v1.1.0). Saved notebooks now have the version line `# v1.1.2`
* `station status` shows the first 5 lines of each output, not only the first line ([#169](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/169))
  * an error whose first line is only its name now shows its message too. Blank lines are left out, and the number of lines not shown is given
  * `station status --lines <n>` shows more or fewer. `station run` and `restart` show 5
  * one very long line is cut (at 1000 characters for 5 lines). `station output` still gives all of it
* `station figure --png` gives a PNG of a cell that shows itself as something else, such as a Plots.jl figure, which is an SVG ([#170](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/170))
  * the notebook's process draws the cell's value as a PNG, so the cell must have run in this session. What the cell shows does not change
  * without `--png` the image is what the cell shows, as before

## [0.13.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.13.0...v0.13.1) (2026-12-15)

### Features

* manual `Fresh install` action on remote host rows in the launcher
  * clicking `Fresh install` on any connected or disconnected SSH host row bypasses the cached quick-reconnect entry, pulls the latest commit from `main`, runs `Pkg.instantiate()` cleanly, stops any existing SpaceStation servers on that node after the new version is ready, and launches a fresh server
  * shows a confirmation prompt before stopping running notebooks or terminals inside SpaceStation on that node, while leaving files on disk, sibling nodes on shared home storage, and cluster allocations untouched
  * exposes `POST /api/v1/remote/open?host=<host>&fresh=1` for scripting and launcher integration, and resets the fresh flag once connected so later automatic tunnel reconnects remain non-destructive

## [0.13.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.12.4...v0.13.0) (2026-12-15)

### Features

* built-in file viewers for PDFs, images, media, fonts, tables, Markdown, HTML, JSON, and binary files with zero added dependencies
  * clicking a PDF, PNG, JPEG, GIF, WebP, AVIF, BMP, ICO, SVG, video, audio, or font file in the workspace tree now opens a native viewer directly in a SpaceStation tab instead of failing with "not a UTF-8 text file"
  * PDFs render through the browser's built-in PDF engine with native search, zoom, page navigation, print, reload, open-in-tab, and download actions
  * raster images and SVGs support smooth zoom (`-`, `+`, `Fit`, `1:1`, double-click toggle, `Alt+wheel`), drag-to-pan, and a checkerboard, light, or dark backdrop toggle for transparent figures
  * CSV and TSV files open as sortable, filterable tables with sticky headers, row numbers, numeric column sorting, and pagination, with a one-click `Table` / `Source` switch
  * Markdown files open in a rendered preview with GitHub-flavored tables, task lists, code blocks with copy buttons, and automatic resolution of relative workspace images, plus a `Preview` / `Source` switch
  * SVG, HTML, and JSON files offer a two-mode switch (`Preview` / `Source` for SVG and HTML, `Source` / `Tree` for JSON). HTML previews run inside a strictly sandboxed iframe (`sandbox="allow-scripts"`) isolated from SpaceStation's origin and cookies
  * audio and video files stream through HTTP byte-range (`206 Partial Content`) responses with conditional `ETag` caching (`304 Not Modified`), working locally, through file helpers, and over remote SSH proxies
  * unrecognized binary files display a summary card with file size, MIME type, download, and reload actions
  * all viewer components live in a lazy-loaded module so plain code tabs and initial workspace startup stay fast
* keyboard shortcuts to close the active tab ([#167](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/167))
  * on macOS, `⌘W` works anywhere and `Ctrl+W` works outside the terminal. On Windows and Linux, `Ctrl+W` and `Alt+W` work outside the terminal
  * works from a notebook cell, an open file, or the sidebar, while leaving `Ctrl+W` and `Alt+W` untouched inside the terminal shell
  * respects open modal dialogs so holding or repeating the shortcut does not close tabs behind a confirmation prompt

## [0.12.4](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.12.3...v0.12.4) (2026-12-15)

### Bug Fixes

* browser zoom no longer shifts the viewport left or right when zooming into part of a notebook
  * the workspace shell used `Element.scrollIntoView()` inside a `ResizeObserver` that ran on every background refresh poll and window focus event, panning a zoomed browser viewport back toward the active editor tab or terminal tab every few seconds
  * tab strips now adjust only their own horizontal `scrollLeft` directly when overflowing or resizing, keeping the active tab visible without moving the zoomed page viewport
  * `Ctrl` and `Meta` modified wheel gestures over tab strips are ignored so pinch-zoom and `Ctrl+wheel` zoom on macOS and Windows do not scroll the tab bar

## [0.12.3](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.12.2...v0.12.3) (2026-12-01)

### Features

* a notebook with heavy figures opens at once: a heavy image is sent to the page as an address, and loaded by the browser when it comes near the screen ([#165](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/165))
  * every cell's output used to be sent to the page before it showed the first cell, in one message. A notebook whose figures added up to 290 MB crashed the browser tab. Measured with 29 figures of 10 MB each: the notebook is on screen after 1.7 s, where the tab crashed after 19 s, and the page uses 36 MB of memory
  * this goes for an image output of 1 MB or more, and for a heavy image embedded in an HTML output, which is what PlutoUI's `LocalResource` writes. The image is fetched when you scroll near it, and a PNG has its place kept free until then, so the page does not jump
  * nothing else about a notebook changes: an output that runs a script or holds a `@bind` widget is sent whole as before, and exported HTML and the saved outputs still hold every image
  * `SPACESTATION_DEFER_HEAVY_OUTPUTS=0` in the environment of the server turns it off

## [0.12.2](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.12.1...v0.12.2) (2026-12-01)

### Features

* a notebook whose outputs are heavy says so ([#163](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/163))
  * every cell's output is sent to the page before it shows the first cell. A notebook whose figure cells each embedded a 10 MB image came to 290 MB, stayed on "Loading cells..." for good, and nothing said why
  * the page now says under "Loading cells..." how much it is downloading, from 20 MB, and what to do if it never loads
  * `station status` marks an output over 1 MB with its size and, from 20 MB in total, says how much there is, in how many cells, and which cell is the largest. `station run` and `restart` say the same on a `NOTE:` line before their `RESULT:` line
  * the answers of `station status --json` and `run --json` carry `output_bytes`, for each cell and for the notebook
  * `station guide run` tells an agent to keep outputs light: a small preview in the cell, the full figure in a file

## [0.12.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.12.0...v0.12.1) (2026-12-01)

### Bug Fixes

* the launcher no longer says "The folders on this machine could not be read" right after SpaceStation starts ([#161](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/161))
  * SpaceStation answered a second or two before the part of it that reads your folders was up, and the page it opens asked in exactly that moment. The folders were missing until you loaded the page again. Such a request now waits for the start, here and for the folders of another machine
  * the launcher asks a few times before it says folders cannot be read, and when a later read succeeds the message goes away by itself
  * a hub lost track of its own file helpers while they started, and could start one too many on a slow machine

## [0.12.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.11.2...v0.12.0) (2026-11-30)

### Features

* `SpaceStation.run()` is the `spacestation` command, from Julia: one way to start ([#158](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/158))
  * `SpaceStation.run()` starts the launcher, `SpaceStation.run("~/project")` opens a folder as a workspace, `SpaceStation.run("notebook.jl")` opens one notebook, with `port=`, `on_code_change="autorun"`, `launch_browser=false` and `agents_md=` for the command's flags. Whatever one of the two starts, the other starts too
  * from a REPL (the only way on Julia 1.10 and 1.11, which have no apps) you now get the same hub the command gives: several folders at once, and a workspace on another machine as a page of your own

### Changed, and may need a change of yours

* `SpaceStation.run(; kwargs...)` with Pluto's keywords was one server in your own process. That is now `SpaceStation.run_server(; kwargs...)`, with every keyword as before. `run` refuses a keyword the command has no flag for (`host=`, `require_secret_for_access=`, …) and names `run_server`, where it could have quietly started something else ([#158](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/158))
* unchanged: `run(notebook=…)`, `run(hub=…)`, `run(::ServerSession)` and `run!`

### Bug Fixes

* SpaceStation stops with what started it, and leaves nothing running ([#158](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/158))
  * Ctrl-C could land in a background task of the hub: it stayed up, was killed fifteen seconds later, and left its workspace servers running. The hub now shuts down the ordinary way when the process that started it is interrupted or is gone, however it went (killed, its terminal closed). This was true of the `spacestation` command too
  * stopping no longer prints "the workspace server did not start" or "A background task failed", and a hub no longer tells you to restart Julia

## [0.11.2](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.11.1...v0.11.2) (2026-11-30)

### Bug Fixes

* a workspace on another machine no longer opens as "Not found!" when SpaceStation was started with `SpaceStation.run()` ([#156](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/156))
  * a server started that way is not a hub, and listed the machine's workspaces at an address only a hub can serve. It now opens the machine at the machine's own address
* an address of a workspace that leads nowhere (an old tab after a restart, a machine that is not connected yet) is a page that says what is the matter and links to the launcher, where it was a line of JSON ([#156](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/156))

## [0.11.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.11.0...v0.11.1) (2026-11-30)

### Bug Fixes

* a disabled cell is not "changed but not run", in the browser or for an agent ([#154](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/154))
  * a disabled cell, and every cell that depends on it, stayed marked as changed through every run and every reopening of the notebook. The browser kept counting them, `station status` listed them as STALE, and `station run --stale` answered "ok (62 cells ran)" for 62 cells of which none ran
  * switching a cell off by editing the file now waits for a run like any other change, and a cell switched on again in the file runs
  * `station status`, `output`, `run` and `restart` say DISABLED and DISABLED-UPSTREAM, and count such cells as disabled, not as run

## [0.11.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.10.3...v0.11.0) (2026-11-28)

### Features

* agents in the terminal: station, the one command; Claude Code, Codex and Antigravity started knowing where they are ([#151](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/151))
  * the terminal's agent button starts Claude Code, Codex or Antigravity, or an agent of your own (a line in `~/.config/spacestation/agents`), with what it needs to know in its instructions for that session. Nothing is set up and nothing is written into the project
  * `station` is the one command: `guide`, `context` (what you are looking at), `new`, `open`, `show --cell`, `check` (is the file a notebook that opens and can run), `id`, `agents`, and `status` / `run` / `output` / `figure` as before. A notebook that is not open is opened behind what you are reading
  * `pluto-collab` and `spacestation collab` are gone: `station` does all of it. The block in `AGENTS.md` is three lines, and is never written unasked
  * sandboxes: a Codex session started through `station` may reach this machine's own address and nothing else; `station` runs outside Claude Code's sandbox where that is on; Antigravity is told to run it outside its own. Running a notebook stays yours to allow

### Bug Fixes

* closing a terminal whose shell would not go (one with an agent in it) no longer freezes the whole hub ([#151](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/151))
* a server started from inside an agent's shell no longer passes that agent's session on to every terminal ([#151](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/151))
* the buttons that make a new terminal stay in sight when the tabs overflow ([#151](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/151))

## [0.10.3](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.10.2...v0.10.3) (2026-11-27)

### Bug Fixes

* the mouse reaches programs in a terminal on Windows 10 (the wheel scrolls, a click clicks) ([#149](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/149))

## [0.10.2](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.10.1...v0.10.2) (2026-11-18)

### Bug Fixes

* two nodes of one cluster at once: a secret is proven before it is used, and an installed version is never changed ([#146](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/146))
* text selected in a program that takes the mouse can be copied from the terminal ([#147](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/147))

## [0.10.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.10.0...v0.10.1) (2026-11-17)

### Bug Fixes

* no focus ring around a notebook frame ([#144](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/144))

### Documentation

* a README for the new design, with new figures in light and dark ([#141](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/141))
* README figures in a mix of light and dark ([#142](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/142))
* README figures spread over three looks and three terminal layouts ([#143](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/143))

## [0.10.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.9.2...v0.10.0) (2026-11-17)

### Features

* the shell redesigned as glass islands; terminal, tabs, storage and launcher mechanics ([#131](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/131))
* the shell starts without the network; file editor, rename, tree keys, terminal and sign-in fixes ([#133](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/133))
* terminals are listed by the server, and a closed one stays closed ([#134](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/134))
* tab mechanics, an offline terminal, and two fixes for processes a hub leaves or adopts ([#135](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/135))
* a sign-in that survives a hub restart, and a cookie only this server's pages can use ([#136](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/136))
* a workspace on another machine is a page on the local hub ([#137](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/137))

### Bug Fixes

* a folder's names are listed by letter, not by case ([#138](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/138))

## [0.9.2](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.9.1...v0.9.2) (2026-11-16)

### Features

* support both HTTP.jl 1.x and 2.x (from Pluto, [#3608](https://github.com/JuliaPluto/Pluto.jl/pull/3608))

### Bug Fixes

* html render improvement (from Pluto, [#3554](https://github.com/JuliaPluto/Pluto.jl/pull/3554))
* list names from `using` on Julia 1.13 (from Pluto, [#3629](https://github.com/JuliaPluto/Pluto.jl/pull/3629))
* an update on a node waits for a terminal job, never swaps code under a running hub, and never deletes the clone on an SSH hiccup
* text typed in a cell is no longer taken back by a reload of our own older save

## [0.9.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.9.0...v0.9.1) (2026-11-16)

### Bug Fixes

* a node runtime that a /tmp cleaner has emptied is staged again, and a hub that dies while starting says so ([#124](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/124))

## [0.9.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.8.1...v0.9.0) (2026-09-21)

### Features

* a hub that never waits on shared storage: node-local runtime, file helpers, and a storage-hang stress test ([#119](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/119))

### Bug Fixes

* the hub only trusts a connection file written by a live process, and a connect goes back to the server it knows first ([#115](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/115))
* a server's own code and state never wait on a cluster filesystem ([#117](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/117))

## [0.8.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.8.0...v0.8.1) (2026-09-16)

### Bug Fixes

* the node hub and its children write to a node-local depot, never to the shared one ([#111](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/111))
* keep the bundled depot on the node's depot path and update registries where they live ([#112](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/112))
* a workspace child never inherits the hub marker, so it parses the package registries ([#113](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/113))

## [0.8.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.7.4...v0.8.0) (2026-09-16)

### Features

* a workspace hub that never runs notebooks — workspaces served at /w/<id>/, relayed to a child server ([#108](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/108))
* the launcher, terminal and desktop shell move behind the workspace hub ([#109](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/109))

## [0.7.4](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.7.3...v0.7.4) (2026-09-16)

### Bug Fixes

* a notebook's Pkg context is built off the serving thread, with the registries read once ([#106](https://github.com/GroupTherapyOrg/SpaceStation.jl/pull/106))

## [0.7.3](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.7.2...v0.7.3) (2026-09-16)


### Bug Fixes

* a retired remote server is killed if it will not exit, and folder listings run off the serving thread ([#103](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/103)) ([25b2781](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/25b2781d9b884c30486309f05df492af0c7b8b60))

## [0.7.2](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.7.1...v0.7.2) (2026-09-15)


### Bug Fixes

* a busy remote server no longer costs an SSH workspace its tunnel, or gets a duplicate ([#98](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/98)) ([fa96830](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/fa968301aa9cc514857ba74717e4a8717732ba54))

## [0.7.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.7.0...v0.7.1) (2026-09-14)


### Bug Fixes

* a notebook tab whose session ended no longer opens the whole workspace inside itself ([887d581](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/887d581215a3f4a977203955a484638b4d68f1a0))
* a remote tunnel no longer fails against a healthy host because its local port was taken ([acac767](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/acac76709e501ac126e1102161037c80dfb5250f))
* desktop PDF export on Windows opens the notebook authenticated ([daa43b2](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/daa43b2ec5517dba13cc85327fab988f4004ec1b))
* saved notebooks keep the upstream Pluto version line instead of SpaceStation's ([5e0a2a0](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/5e0a2a0ec54148f4b8f2a2106491c4e714767bc1))
* support Julia 1.13 ([4bb6e9f](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/4bb6e9f178c0ef4aba943356f9bda5895b525624))
* the desktop Julia picker can follow juliaup's default channel ([7989ad0](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/7989ad0c3e456277582cf8e451c30a2e2888568d))

## [0.7.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.6.4...v0.7.0) (2026-09-02)


### Features

* the launcher re-reads its folders and SSH hosts without a relaunch ([#89](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/89)) ([4a1eb42](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/4a1eb42ad6a3e90b1ddf60dd9ab3e2352a7f21e4))

## [0.6.4](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.6.3...v0.6.4) (2026-09-02)


### Bug Fixes

* take the server's access secret from the server itself, never from a stale connection file ([#87](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/87)) ([8c829d3](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/8c829d3360ab3430acd9f22b7044f4e0d91a71ed))

## [0.6.3](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.6.2...v0.6.3) (2026-09-02)


### Bug Fixes

* real icons in the workspace actions menu, sized like Pluto's own menus ([#85](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/85)) ([485d20d](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/485d20da7ed9b8c23994876fc7c6cb7e14a03ee6))

## [0.6.2](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.6.1...v0.6.2) (2026-09-02)


### Bug Fixes

* a short label for the notebook-environment terminal menu item, with the detail on hover ([#83](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/83)) ([c37a4f3](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/c37a4f3d7e6ec72570e52adf86025668615ace5d))

## [0.6.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.6.0...v0.6.1) (2026-09-02)


### Bug Fixes

* zoom with the webview's own page zoom, not a CSS reimplementation ([#81](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/81)) ([d4d3832](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/d4d3832da8a78c5c102f720184112ef9736d46e8))

## [0.6.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.5.3...v0.6.0) (2026-09-02)


### Features

* switch notebook tabs from the keyboard, and open a notebook's environment in a terminal ([e6a444c](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/e6a444c864a25829a25d62ee421a463515129ce2))


### Bug Fixes

* give every Windows installer its own Package Code, so a newer .msi upgrades in place ([253e5d7](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/253e5d711bfe187fb66f5263bded9348105da268))
* notebook zoom reflows to the window and stays anchored in both engines ([35ba052](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/35ba0520f0bbe143c601f04a0f2414be6212aae5))
* precompile the notebook environment even when the process came up before it existed ([07a1846](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/07a1846ac061dcf30e02bd7e47137077eb24469d))

## [0.5.3](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.5.2...v0.5.3) (2026-09-01)


### Bug Fixes

* never seed AGENTS.md/CLAUDE.md into fresh workspaces ([#74](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/74)) ([202d9b1](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/202d9b17c12cf754ab553ecd0d49f524e2e7bf1f)), closes [#73](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/73)

## [0.5.2](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.5.1...v0.5.2) (2026-09-01)


### Bug Fixes

* compensate the body for zoom, not &lt;main&gt; — kills the proportional left border ([#71](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/71)) ([ecbd4b0](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/ecbd4b0cccbffcb9d9c95c1c57e550ad88da1a60))

## [0.5.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.5.0...v0.5.1) (2026-09-01)


### Bug Fixes

* zoom the notebook, not the app — anchored, scoped, with a reset control ([#69](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/69)) ([0b80039](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/0b80039263158ac353f611d404d2dcb192fc3a3c))

## [0.5.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.4.10...v0.5.0) (2026-08-31)


### Features

* browser-style zoom in the desktop, and a working HTML export ([#67](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/67)) ([5749c8c](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/5749c8c1a25698f8c9ca8dedf37f1414ce2bb027))

## [0.4.10](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.4.9...v0.4.10) (2026-08-31)


### Bug Fixes

* desktop parity — terminal corruption, export cards, Windows app icon ([#64](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/64)) ([4829942](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/48299425d1ef4e13ea8a52a7d8e700f8555ef90e))

## [0.4.9](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.4.8...v0.4.9) (2026-08-30)


### Bug Fixes

* upgrade xterm.js 5.5.0 → 6.0.0 for the desktop app's caps-typing corruption ([#61](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/61)) ([faa51cb](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/faa51cba127ae5f676e810fe843ae0d36d7623f4))

## [0.4.8](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.4.7...v0.4.8) (2026-08-28)


### Bug Fixes

* open a window on Windows — WebView2 had nowhere to write its data ([#56](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/56)) ([bfc71d8](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/bfc71d8402e8ae62a52e1d7fcf20c356cd81ecdd))

## [0.4.7](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.4.6...v0.4.7) (2026-08-26)


### Bug Fixes

* shift the deck tabs into the traffic lights' gap in fullscreen, and show a pointer on tabs ([#53](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/53)) ([ef76598](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/ef765988fba63f62ee3f16e38ade01e67e06b83d))

## [0.4.6](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.4.5...v0.4.6) (2026-08-26)


### Bug Fixes

* stop Pkg.Apps warning about PATH on every bootstrap ([#51](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/51)) ([ef9998a](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/ef9998a89d14c5959ef73c9cb9ea2cef48ed274d))

## [0.4.5](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.4.4...v0.4.5) (2026-08-25)


### Bug Fixes

* window dragging via a native bridge, and recreate stale WKWebView scrollers ([#49](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/49)) ([19ba976](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/19ba9765075db7e721de3e543cbb1e9916e09db7))

## [0.4.4](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.4.3...v0.4.4) (2026-08-25)


### Bug Fixes

* fit the window to the screen and make shell pages draggable ([#47](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/47)) ([b7bdc28](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/b7bdc28fcab63382ceb58dce325c4fee03acf3f7))

## [0.4.3](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.4.2...v0.4.3) (2026-08-25)


### Bug Fixes

* every Launch Station control is now the one-click action it names ([#45](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/45)) ([413cf5e](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/413cf5ebbe6c23fdb8d6077eb9d9426fab62b439))
* theme toggle must not blank views or lose scrollbars in the desktop app ([#44](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/44)) ([535d88a](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/535d88ac3144c4b84e10cb33953ffa247a9f3552))

## [0.4.2](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.4.1...v0.4.2) (2026-08-25)


### Bug Fixes

* make the Julia update badge show what it will do ([#41](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/41)) ([6a920e4](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/6a920e4ea4e44429418aecc74f96c408b8e9e1c6))

## [0.4.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.4.0...v0.4.1) (2026-08-25)


### Bug Fixes

* give release installer builds their own concurrency lane ([#38](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/38)) ([07c59bd](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/07c59bd191c210ede8ce2e1f5075cfe6d761958d))
* installers must contain SpaceStation, not the platform-suffixed name ([#37](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/37)) ([888752d](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/888752dc201d685d9b4d03ca6ecd82a2543c687e))

## [0.4.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.3.1...v0.4.0) (2026-08-25)


### Features

* SpaceStation desktop app — native shell, Launch Station, release installers ([#34](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/34)) ([2256740](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/225674040d0ab27966391440c546c196bee1992c))

## [0.3.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.3.0...v0.3.1) (2026-08-24)


### Bug Fixes

* repair xterm scroll state when a hidden terminal tab is revealed ([#32](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/32)) ([e90a860](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/e90a860b819544c57d3239216179ba598af5308f))

## [0.3.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.2.7...v0.3.0) (2026-08-22)


### Features

* SSH workspace robustness, Safe preview fixes, and .plutojl support ([#28](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/28)) ([96aef78](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/96aef78364308231dcfab65e6bb3aabb517e9664))

## [0.2.7](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.2.6...v0.2.7) (2026-08-18)


### Bug Fixes

* build the folder picker's paths on the server, not in the browser ([#26](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/26)) ([e6c1718](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/e6c1718b2cb8170c0d937d9f4184eb8d65b2266e))
* list the workspace sidebar breadth-first and load it folder by folder ([#24](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/24)) ([77e0718](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/77e071810fd42fe6e96fb1b45022f5e806684f8c))

## [0.2.6](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.2.5...v0.2.6) (2026-07-13)


### Bug Fixes

* avoid duplicate terminal on refresh ([#22](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/22)) ([d78dcee](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/d78dcee555f75c7fa7fb1a781ba17c3516a056b3))

## [0.2.5](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.2.4...v0.2.5) (2026-07-13)


### Bug Fixes

* terminal paste duplication and permission prompts ([#20](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/20)) ([03ba583](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/03ba583a6a9189fc3ab339a060e61f200285b6b6))

## [0.2.4](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.2.3...v0.2.4) (2026-07-10)


### Bug Fixes

* harden remote, collab, and terminal workflows ([#18](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/18)) ([f8275e1](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/f8275e10a9c1b7999965ad7d3045f483ca0104c2))

## [0.2.3](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.2.2...v0.2.3) (2026-07-07)


### Bug Fixes

* collab run reported "ok" when Safe Preview blocked execution entirely ([#16](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/16)) ([9f8dccc](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/9f8dccc1212a1d6f232cb5a55f152c506b1f9235))

## [0.2.2](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.2.1...v0.2.2) (2026-07-07)


### Bug Fixes

* merge upstream Pluto.jl v1.0.3 (CodeMirror 2002.0.8, lezer-julia 1.2 compat, editor polish) ([b99f582](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/b99f58217366fce9a6ab8bf40b1e5b6374dd6a4c))
* merge upstream Pluto.jl v1.0.3 (CodeMirror 2002.0.8, lezer-julia 1.2, editor polish) ([c36393f](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/c36393f8c223b12222ef500c35c43b253b683c89))
* unsuppressible in-page confirmation for the hub's destructive actions ([#12](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/12)) ([e3616f0](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/e3616f08750a8dfae1d64711d40b508296c88aed))
* Windows notebook saves failed while the file watcher holds the file ([d150762](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/d1507621924bb29428295a9e03d65b1305bbfdb5))

## [0.2.1](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.2.0...v0.2.1) (2026-07-06)


### Bug Fixes

* registration notes must say 'changelog'/'breaking' for AutoMerge ([#9](https://github.com/GroupTherapyOrg/SpaceStation.jl/issues/9)) ([c115b08](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/c115b0833d8172a3856c845943bc071b6dd8dc2a))

## [0.2.0](https://github.com/GroupTherapyOrg/SpaceStation.jl/compare/v0.1.0...v0.2.0) (2026-07-06)


### Features

* automate General-registry releases with release-please ([afe2169](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/afe21695d7b2d32cf949f345539b7548a664259e))
* automate General-registry releases with release-please ([10523e0](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/10523e00ca1a81c3154fec91878be1b2bc6e86b0))


### Bug Fixes

* bootstrap the secret cookie via / before opening /index.html in E2E ([e8f87cd](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/e8f87cda8e94bdb8d978f77ddc132648b1ba9636))
* bundler chokes on SVG fragment refs; config test misses the workspace kwarg alias ([f65398b](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/f65398b2171ccf89cc908403076b98536a5841c9))
* harden the two-file collab editing against races ([ca83e2c](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/ca83e2c5c6f7eed4a52da2a3a944f5c55a086f0e))
* harden the two-file collab editing against races ([91c6b90](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/91c6b90c3bc9894cd50f85e0b7979f2aac15d04c))
* Julia 1.10 precompile, test-suite parse errors, Bundle without PAT ([9446d45](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/9446d4523b4d3972da42d83680d930a39ee47219))
* Julia 1.10 precompile, test-suite parse errors, Bundle without PAT ([3645874](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/364587406ef944185cdc41fdbbdbd9fb66e69bfa))
* pin the open-and-run Pkg tests to autorun sessions ([a2727dd](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/a2727dd10c92a0643cbdc9653a38966820865c3b))
* run the E2E server in autorun — the lazy default breaks Safe Preview tests ([2d83104](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/2d83104b988ae6d29a40b57d07807bfce2fc988f))
* transparent PNG/ICO favicons (qlmanage had baked a white background) ([75e1450](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/75e1450984fdc392cec55891eb6d03e035632b7d))
* two more lazy-default test casualties (nested-Pluto timeout, E2E landing page) ([0fbed94](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/0fbed94612142a258fa46a3c41c231311a614ee3))
* TypeScript check errors; treat prerelease Julia as informational ([83c98a3](https://github.com/GroupTherapyOrg/SpaceStation.jl/commit/83c98a365aab5fc5f4fe63530b8961e84312a309))
