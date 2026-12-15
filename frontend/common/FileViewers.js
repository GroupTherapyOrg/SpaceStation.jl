// Built-in zero-dependency file viewers for SpaceStation (PDF, images, SVG, video, audio, fonts,
// CSV/TSV tables, Markdown preview, sandboxed HTML preview, JSON tree, and binary info cards).
// Dynamically imported by land.js only when a viewable file tab is opened, so startup stays instant.

import { html, useState, useEffect, useCallback, useRef, useMemo } from "../imports/Preact.js"
import { file_icon } from "./Icons.js"

/** @typedef {{ path: string, name: string, size: number, mtime: number, mime: string, inline: boolean }} FileMeta */

/** @param {string} p */
export const file_basename = (p) => p.split(/[\\/]/).pop() || p

/** @param {number} bytes */
export const format_bytes = (bytes) => {
    if (!Number.isFinite(bytes) || bytes < 0) return ""
    if (bytes < 1024) return `${bytes} B`
    const units = ["KB", "MB", "GB", "TB"]
    let v = bytes / 1024
    let i = 0
    while (v >= 1024 && i < units.length - 1) {
        v /= 1024
        i++
    }
    return `${v >= 100 ? Math.round(v) : v.toFixed(v >= 10 ? 1 : 2)} ${units[i]}`
}

/** @param {number} sec */
const format_duration = (sec) => {
    if (!Number.isFinite(sec) || sec < 0) return ""
    const total = Math.floor(sec)
    const h = Math.floor(total / 3600)
    const m = Math.floor((total % 3600) / 60)
    const s = total % 60
    const pad = (/** @type {number} */ n) => String(n).padStart(2, "0")
    return h > 0 ? `${h}:${pad(m)}:${pad(s)}` : `${m}:${pad(s)}`
}

/** @param {string} path @param {number} [rev] */
export const file_raw_url = (path, rev = 0) => `./api/v1/file?path=${encodeURIComponent(path)}&raw=1${rev > 0 ? `&v=${rev}` : ""}`

/** @param {string} path */
export const file_download_url = (path) => `./api/v1/file?path=${encodeURIComponent(path)}&download=1`

/** @param {string} path */
const file_meta_url = (path) => `./api/v1/file?path=${encodeURIComponent(path)}&meta=1`

/** Resolve a relative asset path from a workspace file (works with POSIX `/` and Windows `\`).
 *  @param {string} base_file_path
 *  @param {string} rel
 */
const resolve_workspace_asset = (base_file_path, rel) => {
    let clean_rel = rel.split("#")[0]?.split("?")[0] ?? ""
    if (clean_rel === "") return null
    try {
        clean_rel = decodeURIComponent(clean_rel)
    } catch {}
    const sep = base_file_path.includes("\\") && !base_file_path.includes("/") ? "\\" : "/"
    const norm_base = base_file_path.replace(/\\/g, "/")
    const dir_end = norm_base.lastIndexOf("/")
    const dir = dir_end >= 0 ? norm_base.slice(0, dir_end) : ""
    const parts = (dir === "" ? [] : dir.split("/")).concat(clean_rel.replace(/\\/g, "/").split("/"))
    /** @type {string[]} */
    const out = []
    for (let i = 0; i < parts.length; i++) {
        const seg = parts[i] ?? ""
        if (seg === "" && i > 0) continue
        if (seg === ".") continue
        if (seg === "..") {
            if (out.length > 1 || (out.length === 1 && out[0] !== "" && !/^[A-Za-z]:$/.test(out[0] ?? ""))) out.pop()
            continue
        }
        out.push(seg)
    }
    const joined = out.join(sep)
    return sep === "/" && !joined.startsWith("/") && norm_base.startsWith("/") ? "/" + joined : joined
}

/** Probe `/api/v1/file?meta=1` without transferring file bytes; detects older remote servers cleanly.
 *  @param {string} path
 *  @param {number} rev
 *  @param {boolean} enabled
 */
const useFileMeta = (path, rev, enabled) => {
    const [state, set_state] = useState(
        /** @type {{ loading: boolean, meta: FileMeta | null, error: string | null, legacy_server: boolean }} */ ({
            loading: true,
            meta: null,
            error: null,
            legacy_server: false,
        })
    )
    useEffect(() => {
        if (!enabled) return
        let cancelled = false
        set_state((prev) => ({ ...prev, loading: true, error: null, legacy_server: false }))
        ;(async () => {
            try {
                const r = await fetch(file_meta_url(path))
                if (cancelled) return
                const ctype = (r.headers.get("Content-Type") ?? "").toLowerCase()
                if (r.status === 415 || (r.ok && !ctype.includes("application/json"))) {
                    set_state({ loading: false, meta: null, error: null, legacy_server: true })
                    return
                }
                if (!r.ok) {
                    const txt = await r.text().catch(() => "")
                    let msg = txt.trim() || `HTTP ${r.status}`
                    try {
                        const j = JSON.parse(txt)
                        if (j?.error) msg = String(j.error)
                        else if (j?.detail) msg = String(j.detail)
                    } catch {}
                    set_state({ loading: false, meta: null, error: msg, legacy_server: false })
                    return
                }
                /** @type {FileMeta} */
                const meta = await r.json()
                if (!cancelled) set_state({ loading: false, meta, error: null, legacy_server: false })
            } catch (e) {
                if (!cancelled) set_state({ loading: false, meta: null, error: String(e?.message ?? e), legacy_server: false })
            }
        })()
        return () => {
            cancelled = true
        }
    }, [path, rev, enabled])
    return state
}

/** @param {{ id: string }} props */
const Ico = ({ id }) => html`<svg class="ico" aria-hidden="true"><use href=${`#${id}`} /></svg>`

/** @param {{ options: Array<{ id: string, label: string }>, value: string, on_change: (id: string) => void }} props */
export const ModeSwitch = ({ options, value, on_change }) => html`<div class="viewer-mode-switch" role="group" aria-label="View mode">
    ${options.map(
        (opt) =>
            html`<button
                type="button"
                class="viewer-mode-btn ${value === opt.id ? "active" : ""}"
                aria-pressed=${value === opt.id ? "true" : "false"}
                onClick=${() => on_change(opt.id)}
            >
                ${opt.label}
            </button>`
    )}
</div>`

/** @param {{ path: string, on_reload?: () => void, show_external?: boolean, show_download?: boolean }} props */
const ViewerActions = ({ path, on_reload, show_external = true, show_download = true }) => html`<div class="viewer-actions">
    ${on_reload != null
        ? html`<button type="button" class="icon-button viewer-btn" onClick=${on_reload} title="Reload from disk" aria-label="Reload from disk">
              <${Ico} id="i-refresh" />
          </button>`
        : null}
    ${show_external
        ? html`<a
              class="icon-button viewer-btn"
              href=${file_raw_url(path)}
              target="_blank"
              rel="noopener noreferrer"
              title="Open in new browser tab"
              aria-label="Open in new browser tab"
          >
              <${Ico} id="i-external" />
          </a>`
        : null}
    ${show_download
        ? html`<a class="icon-button viewer-btn" href=${file_download_url(path)} download=${file_basename(path)} title="Download file" aria-label="Download file">
              <${Ico} id="i-download" />
          </a>`
        : null}
</div>`

/** @param {{ path: string, title: string, detail: string, show_download?: boolean, on_reload?: () => void }} props */
const ViewerNotice = ({ path, title, detail, show_download = false, on_reload }) => {
    const fi = file_icon(file_basename(path))
    return html`<div class="viewer-center">
        <div class="viewer-card">
            <div class="viewer-card-icon ${fi.kind}"><${Ico} id=${fi.icon} /></div>
            <div class="viewer-card-title">${title}</div>
            <p class="viewer-card-detail">${detail}</p>
            <div class="viewer-card-actions">
                ${show_download
                    ? html`<a class="text-button primary" href=${file_download_url(path)} download=${file_basename(path)}>Download</a>`
                    : null}
                ${on_reload != null ? html`<button type="button" class="text-button" onClick=${on_reload}>Retry</button>` : null}
            </div>
        </div>
    </div>`
}

// =================================================================================================
// 1. PDF viewer (native browser PDF engine — PDFium / PDF.js / PDFKit, 0 KB JS overhead)
// =================================================================================================

/** @param {{ path: string, label?: string, visible: boolean }} props */
export const PdfViewer = ({ path, label, visible }) => {
    const [rev, set_rev] = useState(0)
    const [shown, set_shown] = useState(false)
    useEffect(() => {
        if (visible && !shown) set_shown(true)
    }, [visible, shown])

    const { loading, meta, error, legacy_server } = useFileMeta(path, rev, shown)
    const reload = useCallback(() => set_rev((n) => n + 1), [])
    const too_large = meta != null && meta.size > 100_000_000

    return html`<div class="file-pane viewer-pane">
        <div class="file-toolbar">
            <span class="file-path" title=${path}>${label ?? path}</span>
            ${meta != null ? html`<span class="viewer-meta">${format_bytes(meta.size)}</span>` : null}
            <${ViewerActions} path=${path} on_reload=${reload} show_external=${!legacy_server && !too_large} show_download=${!legacy_server} />
        </div>
        <div class="viewer-body viewer-pdf-body">
            ${!shown || loading
                ? html`<div class="viewer-center"><span class="viewer-loading">Loading PDF…</span></div>`
                : legacy_server
                  ? html`<${ViewerNotice}
                        path=${path}
                        title="Remote SpaceStation update needed"
                        detail="This workspace is running an older SpaceStation server that does not serve binary files yet. Update SpaceStation on that host to view PDFs inline."
                        on_reload=${reload}
                    />`
                  : error != null
                    ? html`<${ViewerNotice} path=${path} title="Could not open PDF" detail=${error} on_reload=${reload} />`
                    : too_large
                      ? html`<${ViewerNotice}
                            path=${path}
                            title="PDF is larger than 100 MB"
                            detail=${`${file_basename(path)} is ${format_bytes(meta.size)}. Download it to view in your system PDF reader.`}
                            show_download=${true}
                        />`
                      : html`<iframe
                            key=${rev}
                            class="viewer-pdf-frame"
                            src=${file_raw_url(path, rev)}
                            title=${file_basename(path)}
                        ></iframe>`}
        </div>
    </div>`
}

// =================================================================================================
// 2. Image & SVG viewer (native hardware-accelerated <img>, zoom, drag-pan, backdrop toggle)
// =================================================================================================

const ZOOM_STEPS = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4, 6, 8]
const BACKDROPS = /** @type {const} */ (["checker", "light", "dark"])

/** @param {{
 *   path: string,
 *   label?: string,
 *   visible: boolean,
 *   mode_switch?: any,
 *   live_svg_text?: string | null,
 *   external_rev?: number,
 * }} props */
export const ImageViewer = ({ path, label, visible, mode_switch = null, live_svg_text = null, external_rev = 0 }) => {
    const [rev, set_rev] = useState(0)
    const [shown, set_shown] = useState(false)
    const [zoom, set_zoom] = useState(/** @type {"fit" | number} */ ("fit"))
    const [backdrop, set_backdrop] = useState(/** @type {"checker" | "light" | "dark"} */ ("checker"))
    const [dims, set_dims] = useState(/** @type {{ w: number, h: number } | null} */ (null))
    const [img_error, set_img_error] = useState(false)
    const [blob_url, set_blob_url] = useState(/** @type {string | null} */ (null))
    const stage_ref = useRef(/** @type {HTMLDivElement | null} */ (null))
    const drag_ref = useRef(/** @type {{ active: boolean, x: number, y: number, sl: number, st: number }} */ ({ active: false, x: 0, y: 0, sl: 0, st: 0 }))

    useEffect(() => {
        if (visible && !shown) set_shown(true)
    }, [visible, shown])

    const total_rev = rev + external_rev
    const { loading, meta, error, legacy_server } = useFileMeta(path, total_rev, shown)

    // For live unsaved SVG edits from Source mode: render via Blob URL inside <img> (script-safe by spec).
    useEffect(() => {
        if (live_svg_text == null) {
            set_blob_url(null)
            return
        }
        const url = URL.createObjectURL(new Blob([live_svg_text], { type: "image/svg+xml" }))
        set_blob_url(url)
        set_img_error(false)
        return () => URL.revokeObjectURL(url)
    }, [live_svg_text])

    const reload = useCallback(() => {
        set_img_error(false)
        set_rev((n) => n + 1)
    }, [])

    const current_scale = useCallback(() => {
        if (zoom !== "fit") return zoom
        const stage = stage_ref.current
        if (stage == null || dims == null || dims.w === 0 || dims.h === 0) return 1
        const pad = 40
        const avail_w = Math.max(1, stage.clientWidth - pad)
        const avail_h = Math.max(1, stage.clientHeight - pad)
        return Math.min(1, avail_w / dims.w, avail_h / dims.h)
    }, [zoom, dims])

    const step_zoom = useCallback(
        (/** @type {1 | -1} */ dir) => {
            const cur = current_scale()
            if (dir > 0) {
                const next = ZOOM_STEPS.find((s) => s > cur + 0.01) ?? ZOOM_STEPS[ZOOM_STEPS.length - 1] ?? 8
                set_zoom(next)
            } else {
                const prev = [...ZOOM_STEPS].reverse().find((s) => s < cur - 0.01) ?? ZOOM_STEPS[0] ?? 0.25
                set_zoom(prev)
            }
        },
        [current_scale]
    )

    const cycle_backdrop = useCallback(() => {
        set_backdrop((b) => BACKDROPS[(BACKDROPS.indexOf(b) + 1) % BACKDROPS.length] ?? "checker")
    }, [])

    const on_pointer_down = useCallback((/** @type {PointerEvent} */ e) => {
        if (e.button !== 0 || zoom === "fit") return
        const el = stage_ref.current
        if (el == null) return
        if (el.scrollWidth <= el.clientWidth && el.scrollHeight <= el.clientHeight) return
        e.preventDefault()
        drag_ref.current = { active: true, x: e.clientX, y: e.clientY, sl: el.scrollLeft, st: el.scrollTop }
        el.classList.add("panning")
        try {
            el.setPointerCapture(e.pointerId)
        } catch {}
    }, [zoom])

    const on_pointer_move = useCallback((/** @type {PointerEvent} */ e) => {
        if (!drag_ref.current.active) return
        const el = stage_ref.current
        if (el == null) return
        el.scrollLeft = drag_ref.current.sl - (e.clientX - drag_ref.current.x)
        el.scrollTop = drag_ref.current.st - (e.clientY - drag_ref.current.y)
    }, [])

    const end_pan = useCallback((/** @type {PointerEvent} */ e) => {
        if (!drag_ref.current.active) return
        drag_ref.current.active = false
        const el = stage_ref.current
        if (el != null) {
            el.classList.remove("panning")
            try {
                el.releasePointerCapture(e.pointerId)
            } catch {}
        }
    }, [])

    // Alt+wheel zooms the image without ever intercepting browser Ctrl/Meta+wheel zoom.
    const on_wheel = useCallback(
        (/** @type {WheelEvent} */ e) => {
            if (!e.altKey || e.ctrlKey || e.metaKey) return
            e.preventDefault()
            step_zoom(e.deltaY < 0 ? 1 : -1)
        },
        [step_zoom]
    )

    const img_src = blob_url ?? file_raw_url(path, total_rev)
    const img_style =
        zoom === "fit" || dims == null
            ? undefined
            : { width: `${Math.round(dims.w * zoom)}px`, height: `${Math.round(dims.h * zoom)}px`, maxWidth: "none", maxHeight: "none" }
    const backdrop_label = backdrop === "checker" ? "Grid" : backdrop === "light" ? "Light" : "Dark"
    const zoom_label = zoom === "fit" ? "Fit" : `${Math.round(zoom * 100)}%`
    const meta_parts = [dims != null ? `${dims.w} × ${dims.h}` : "", meta != null ? format_bytes(meta.size) : ""].filter(Boolean)

    return html`<div class="file-pane viewer-pane">
        <div class="file-toolbar">
            <span class="file-path" title=${path}>${label ?? path}</span>
            ${meta_parts.length > 0 ? html`<span class="viewer-meta">${meta_parts.join(" · ")}</span>` : null}
            ${mode_switch}
            <div class="viewer-controls" role="group" aria-label="Image controls">
                <button type="button" class="text-button viewer-ctrl-btn" onClick=${() => step_zoom(-1)} title="Zoom out (Alt+Scroll)" aria-label="Zoom out">−</button>
                <span class="viewer-zoom-readout" title="Double-click image to toggle Fit / 100%">${zoom_label}</span>
                <button type="button" class="text-button viewer-ctrl-btn" onClick=${() => step_zoom(1)} title="Zoom in (Alt+Scroll)" aria-label="Zoom in">+</button>
                <button type="button" class="text-button viewer-ctrl-btn ${zoom === "fit" ? "active" : ""}" onClick=${() => set_zoom("fit")} title="Fit image to pane">Fit</button>
                <button type="button" class="text-button viewer-ctrl-btn ${zoom === 1 ? "active" : ""}" onClick=${() => set_zoom(1)} title="Actual size (100%)">1:1</button>
                <button type="button" class="text-button viewer-ctrl-btn" onClick=${cycle_backdrop} title="Switch background (checkerboard / light / dark)">${backdrop_label}</button>
            </div>
            <${ViewerActions} path=${path} on_reload=${reload} show_external=${!legacy_server} show_download=${!legacy_server} />
        </div>
        <div
            ref=${stage_ref}
            class="viewer-body viewer-image-stage bg-${backdrop} ${zoom !== "fit" ? "zoomed" : ""}"
            onPointerDown=${on_pointer_down}
            onPointerMove=${on_pointer_move}
            onPointerUp=${end_pan}
            onPointerCancel=${end_pan}
            onWheel=${on_wheel}
        >
            ${!shown || (loading && blob_url == null)
                ? html`<div class="viewer-center"><span class="viewer-loading">Loading image…</span></div>`
                : legacy_server && blob_url == null
                  ? html`<${ViewerNotice}
                        path=${path}
                        title="Remote SpaceStation update needed"
                        detail="This workspace is running an older SpaceStation server that does not serve binary files yet. Update SpaceStation on that host to view images inline."
                        on_reload=${reload}
                    />`
                  : error != null && blob_url == null
                    ? html`<${ViewerNotice} path=${path} title="Could not open image" detail=${error} on_reload=${reload} />`
                    : img_error
                      ? html`<${ViewerNotice}
                            path=${path}
                            title="Browser could not decode this image"
                            detail=${`${file_basename(path)} may be damaged or in an unsupported format.`}
                            show_download=${true}
                            on_reload=${reload}
                        />`
                      : html`<div class="viewer-image-wrap">
                            <img
                                class="viewer-image"
                                src=${img_src}
                                alt=${file_basename(path)}
                                style=${img_style}
                                draggable=${false}
                                onLoad=${(/** @type {Event} */ e) => {
                                    const img = /** @type {HTMLImageElement} */ (e.currentTarget)
                                    set_img_error(false)
                                    if (img.naturalWidth > 0 && img.naturalHeight > 0) set_dims({ w: img.naturalWidth, h: img.naturalHeight })
                                }}
                                onError=${() => set_img_error(true)}
                                onDblClick=${() => set_zoom((z) => (z === "fit" ? 1 : "fit"))}
                            />
                        </div>`}
        </div>
    </div>`
}

// =================================================================================================
// 3. Video & Audio viewer (native <video> / <audio> backed by HTTP Range 206 streaming)
// =================================================================================================

/** @param {{ path: string, label?: string, visible: boolean, media_kind: "video" | "audio" }} props */
export const MediaViewer = ({ path, label, visible, media_kind }) => {
    const [rev, set_rev] = useState(0)
    const [shown, set_shown] = useState(false)
    const [info, set_info] = useState("")
    const [media_err, set_media_err] = useState(false)

    useEffect(() => {
        if (visible && !shown) set_shown(true)
    }, [visible, shown])

    const { loading, meta, error, legacy_server } = useFileMeta(path, rev, shown)
    const reload = useCallback(() => {
        set_media_err(false)
        set_rev((n) => n + 1)
    }, [])

    const meta_parts = [info, meta != null ? format_bytes(meta.size) : ""].filter(Boolean)
    const fi = file_icon(file_basename(path))

    return html`<div class="file-pane viewer-pane">
        <div class="file-toolbar">
            <span class="file-path" title=${path}>${label ?? path}</span>
            ${meta_parts.length > 0 ? html`<span class="viewer-meta">${meta_parts.join(" · ")}</span>` : null}
            <${ViewerActions} path=${path} on_reload=${reload} show_external=${!legacy_server} show_download=${!legacy_server} />
        </div>
        <div class="viewer-body ${media_kind === "video" ? "viewer-video-stage" : "viewer-center"}">
            ${!shown || loading
                ? html`<div class="viewer-center"><span class="viewer-loading">Loading media…</span></div>`
                : legacy_server
                  ? html`<${ViewerNotice}
                        path=${path}
                        title="Remote SpaceStation update needed"
                        detail="Update SpaceStation on this host to stream video and audio inline."
                        on_reload=${reload}
                    />`
                  : error != null
                    ? html`<${ViewerNotice} path=${path} title="Could not open file" detail=${error} on_reload=${reload} />`
                    : media_err
                      ? html`<${ViewerNotice}
                            path=${path}
                            title="Browser could not play this media"
                            detail="The codec or container is not supported by this browser. Download the file to play it locally."
                            show_download=${true}
                            on_reload=${reload}
                        />`
                      : media_kind === "video"
                        ? html`<video
                              key=${rev}
                              class="viewer-video"
                              controls
                              preload="metadata"
                              src=${file_raw_url(path, rev)}
                              onLoadedMetadata=${(/** @type {Event} */ e) => {
                                  const v = /** @type {HTMLVideoElement} */ (e.currentTarget)
                                  const parts = [v.videoWidth > 0 ? `${v.videoWidth} × ${v.videoHeight}` : "", format_duration(v.duration)].filter(Boolean)
                                  set_info(parts.join(" · "))
                              }}
                              onError=${() => set_media_err(true)}
                          ></video>`
                        : html`<div class="viewer-card viewer-audio-card">
                              <div class="viewer-card-icon ${fi.kind}"><${Ico} id=${fi.icon} /></div>
                              <div class="viewer-card-title">${file_basename(path)}</div>
                              ${meta_parts.length > 0 ? html`<div class="viewer-card-sub">${meta_parts.join(" · ")}</div>` : null}
                              <audio
                                  key=${rev}
                                  class="viewer-audio"
                                  controls
                                  preload="metadata"
                                  src=${file_raw_url(path, rev)}
                                  onLoadedMetadata=${(/** @type {Event} */ e) => {
                                      const a = /** @type {HTMLAudioElement} */ (e.currentTarget)
                                      set_info(format_duration(a.duration))
                                  }}
                                  onError=${() => set_media_err(true)}
                              ></audio>
                          </div>`}
        </div>
    </div>`
}

// =================================================================================================
// 4. Font specimen viewer (native FontFace API)
// =================================================================================================

const FONT_SIZES = [14, 18, 24, 34, 48]

/** @param {{ path: string, label?: string, visible: boolean }} props */
export const FontViewer = ({ path, label, visible }) => {
    const [rev, set_rev] = useState(0)
    const [shown, set_shown] = useState(false)
    const [sample, set_sample] = useState("The quick brown fox jumps over the lazy dog 0123456789")
    const [family, set_family] = useState(/** @type {string | null} */ (null))
    const [font_err, set_font_err] = useState(/** @type {string | null} */ (null))

    useEffect(() => {
        if (visible && !shown) set_shown(true)
    }, [visible, shown])

    const { loading, meta, error, legacy_server } = useFileMeta(path, rev, shown)
    const reload = useCallback(() => set_rev((n) => n + 1), [])

    useEffect(() => {
        if (!shown || loading || legacy_server || error != null || meta == null) return
        let cancelled = false
        const name = `ss_font_${Math.random().toString(36).slice(2, 10)}`
        const face = new FontFace(name, `url("${file_raw_url(path, rev)}")`)
        set_font_err(null)
        face.load()
            .then((loaded) => {
                if (cancelled) return
                document.fonts.add(loaded)
                set_family(name)
            })
            .catch((e) => {
                if (!cancelled) set_font_err(String(e?.message ?? e))
            })
        return () => {
            cancelled = true
            try {
                document.fonts.delete(face)
            } catch {}
        }
    }, [path, rev, shown, loading, legacy_server, error, meta])

    return html`<div class="file-pane viewer-pane">
        <div class="file-toolbar">
            <span class="file-path" title=${path}>${label ?? path}</span>
            ${meta != null ? html`<span class="viewer-meta">${format_bytes(meta.size)}</span>` : null}
            <${ViewerActions} path=${path} on_reload=${reload} show_external=${false} show_download=${!legacy_server} />
        </div>
        <div class="viewer-body viewer-font-body">
            ${!shown || loading
                ? html`<div class="viewer-center"><span class="viewer-loading">Loading font…</span></div>`
                : legacy_server
                  ? html`<${ViewerNotice} path=${path} title="Remote SpaceStation update needed" detail="Update SpaceStation on this host to preview font files." on_reload=${reload} />`
                  : error != null || font_err != null
                    ? html`<${ViewerNotice} path=${path} title="Could not load font" detail=${error ?? font_err ?? ""} show_download=${true} on_reload=${reload} />`
                    : html`<div class="viewer-font-sheet">
                          <input
                              type="text"
                              class="viewer-font-input"
                              value=${sample}
                              onInput=${(/** @type {Event} */ e) => set_sample(/** @type {HTMLInputElement} */ (e.currentTarget).value)}
                              aria-label="Preview text"
                          />
                          <div class="viewer-font-waterfall" style=${family != null ? { fontFamily: `"${family}", sans-serif` } : undefined}>
                              ${FONT_SIZES.map(
                                  (sz) => html`<div class="viewer-font-row">
                                      <span class="viewer-font-px">${sz}px</span>
                                      <div class="viewer-font-sample" style=${{ fontSize: `${sz}px` }}>${sample || "Aa Bb Cc"}</div>
                                  </div>`
                              )}
                              <div class="viewer-font-glyphs">
                                  <div>ABCDEFGHIJKLMNOPQRSTUVWXYZ</div>
                                  <div>abcdefghijklmnopqrstuvwxyz</div>
                                  <div>0123456789 !@#$%^&*()_+-=[]{}|;:',.&lt;&gt;/?</div>
                              </div>
                          </div>
                      </div>`}
        </div>
    </div>`
}

// =================================================================================================
// 5. CSV / TSV Table viewer (fast RFC-4180 parser, sorting, filtering, 500-row pagination)
// =================================================================================================

/** Parse RFC-4180 CSV or TSV text into rows without external libraries.
 *  @param {string} text
 *  @param {string} sep
 *  @returns {string[][]}
 */
export const parse_delimited = (text, sep) => {
    /** @type {string[][]} */
    const rows = []
    /** @type {string[]} */
    let row = []
    let field = ""
    let in_quotes = false
    const src = text.charCodeAt(0) === 0xfeff ? text.slice(1) : text
    const n = src.length
    for (let i = 0; i < n; i++) {
        const ch = src[i]
        if (in_quotes) {
            if (ch === '"') {
                if (i + 1 < n && src[i + 1] === '"') {
                    field += '"'
                    i++
                } else {
                    in_quotes = false
                }
            } else {
                field += ch
            }
        } else if (ch === '"' && field === "") {
            in_quotes = true
        } else if (ch === sep) {
            row.push(field)
            field = ""
        } else if (ch === "\r" || ch === "\n") {
            if (ch === "\r" && i + 1 < n && src[i + 1] === "\n") i++
            row.push(field)
            rows.push(row)
            row = []
            field = ""
        } else {
            field += ch
        }
    }
    if (field !== "" || row.length > 0) {
        row.push(field)
        rows.push(row)
    }
    // Trim trailing completely blank lines
    while (rows.length > 0 && rows[rows.length - 1]?.every((c) => c === "")) rows.pop()
    return rows
}

const TABLE_PAGE_SIZE = 500

/** @param {{
 *   path: string,
 *   label?: string,
 *   text: string,
 *   delimiter: "," | "\t",
 *   mode_switch?: any,
 *   on_reload?: () => void,
 * }} props */
export const TableViewer = ({ path, label, text, delimiter, mode_switch = null, on_reload }) => {
    const [query, set_query] = useState("")
    const [sort, set_sort] = useState(/** @type {{ col: number, dir: "asc" | "desc" } | null} */ (null))
    const [page, set_page] = useState(0)

    const parsed = useMemo(() => {
        const rows = parse_delimited(text, delimiter)
        if (rows.length === 0) return { headers: /** @type {string[]} */ ([]), body: /** @type {string[][]} */ ([]) }
        const raw_head = rows[0] ?? []
        let width = raw_head.length
        for (let i = 1; i < rows.length; i++) {
            const len = rows[i]?.length ?? 0
            if (len > width) width = len
        }
        const headers = Array.from({ length: width }, (_, i) => {
            const h = (raw_head[i] ?? "").trim()
            return h !== "" ? h : `Col ${i + 1}`
        })
        return { headers, body: rows.slice(1) }
    }, [text, delimiter])

    // Reset page when filter, sort, or data changes
    useEffect(() => {
        set_page(0)
    }, [query, sort, text])

    const filtered = useMemo(() => {
        const q = query.trim().toLowerCase()
        const indexed = parsed.body.map((cells, idx) => ({ idx, cells }))
        const kept = q === "" ? indexed : indexed.filter(({ cells }) => cells.some((c) => c.toLowerCase().includes(q)))
        if (sort == null) return kept
        const { col, dir } = sort
        const sign = dir === "asc" ? 1 : -1
        return [...kept].sort((a, b) => {
            const av = (a.cells[col] ?? "").trim()
            const bv = (b.cells[col] ?? "").trim()
            if (av === bv) return a.idx - b.idx
            if (av === "") return 1
            if (bv === "") return -1
            const an = Number(av)
            const bn = Number(bv)
            if (Number.isFinite(an) && Number.isFinite(bn)) return (an - bn) * sign
            return av.localeCompare(bv, undefined, { numeric: true, sensitivity: "base" }) * sign
        })
    }, [parsed.body, query, sort])

    const toggle_sort = useCallback((/** @type {number} */ col) => {
        set_sort((prev) => {
            if (prev == null || prev.col !== col) return { col, dir: "asc" }
            if (prev.dir === "asc") return { col, dir: "desc" }
            return null
        })
    }, [])

    const total_pages = Math.max(1, Math.ceil(filtered.length / TABLE_PAGE_SIZE))
    const safe_page = Math.min(page, total_pages - 1)
    const slice = filtered.slice(safe_page * TABLE_PAGE_SIZE, (safe_page + 1) * TABLE_PAGE_SIZE)
    const count_label =
        query.trim() === ""
            ? `${parsed.body.length.toLocaleString()} rows · ${parsed.headers.length} cols`
            : `${filtered.length.toLocaleString()} / ${parsed.body.length.toLocaleString()} rows`

    return html`<div class="file-pane viewer-pane">
        <div class="file-toolbar">
            <span class="file-path" title=${path}>${label ?? path}</span>
            <span class="viewer-meta">${count_label}</span>
            <input
                type="search"
                class="viewer-filter-input"
                placeholder="Filter rows…"
                value=${query}
                onInput=${(/** @type {Event} */ e) => set_query(/** @type {HTMLInputElement} */ (e.currentTarget).value)}
                aria-label="Filter table rows"
            />
            ${mode_switch}
            <${ViewerActions} path=${path} on_reload=${on_reload} show_external=${false} show_download=${true} />
        </div>
        <div class="viewer-body viewer-table-wrap">
            ${parsed.headers.length === 0
                ? html`<div class="viewer-center"><span class="viewer-loading">Empty file</span></div>`
                : html`<table class="viewer-table">
                      <thead>
                          <tr>
                              <th class="viewer-table-rownum">#</th>
                              ${parsed.headers.map(
                                  (h, i) =>
                                      html`<th
                                          class="viewer-table-head ${sort?.col === i ? `sorted-${sort.dir}` : ""}"
                                          onClick=${() => toggle_sort(i)}
                                          title="Click to sort"
                                      >
                                          <span class="viewer-th-label">${h}</span>
                                          <span class="viewer-sort-mark" aria-hidden="true">${sort?.col === i ? (sort.dir === "asc" ? "▲" : "▼") : ""}</span>
                                      </th>`
                              )}
                          </tr>
                      </thead>
                      <tbody>
                          ${slice.map(
                              ({ idx, cells }) => html`<tr key=${idx}>
                                  <td class="viewer-table-rownum">${idx + 1}</td>
                                  ${parsed.headers.map((_, c) => html`<td>${cells[c] ?? ""}</td>`)}
                              </tr>`
                          )}
                      </tbody>
                  </table>`}
        </div>
        ${total_pages > 1
            ? html`<div class="viewer-pager">
                  <button type="button" class="text-button" disabled=${safe_page === 0} onClick=${() => set_page((p) => Math.max(0, p - 1))}>Previous</button>
                  <span class="viewer-meta">
                      Rows ${(safe_page * TABLE_PAGE_SIZE + 1).toLocaleString()}–${Math.min((safe_page + 1) * TABLE_PAGE_SIZE, filtered.length).toLocaleString()} of ${filtered.length.toLocaleString()}
                      (page ${safe_page + 1} / ${total_pages})
                  </span>
                  <button type="button" class="text-button" disabled=${safe_page >= total_pages - 1} onClick=${() => set_page((p) => Math.min(total_pages - 1, p + 1))}>Next</button>
              </div>`
            : null}
    </div>`
}

// =================================================================================================
// 6. Markdown viewer (zero-dep, pure Preact VNode renderer — zero innerHTML, zero XSS surface)
// =================================================================================================

/** @param {string} href */
const is_safe_link = (href) => {
    const trimmed = href.trim()
    if (trimmed.startsWith("#") || trimmed.startsWith("/") || trimmed.startsWith("./") || trimmed.startsWith("../")) return true
    try {
        const u = new URL(trimmed, "https://placeholder.invalid/")
        return u.protocol === "http:" || u.protocol === "https:" || u.protocol === "mailto:"
    } catch {
        return false
    }
}

/** @param {string} src @param {string} md_path */
const resolve_md_image_src = (src, md_path) => {
    const trimmed = src.trim()
    if (/^https?:\/\//i.test(trimmed) || /^data:image\/(?:png|jpe?g|gif|webp|avif|svg\+xml);/i.test(trimmed)) return trimmed
    if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(trimmed)) return null // block javascript:, file:, etc.
    const resolved = resolve_workspace_asset(md_path, trimmed)
    return resolved == null ? null : file_raw_url(resolved)
}

/** Parse inline Markdown into Preact VNodes safely (no HTML injection).
 *  @param {string} text
 *  @param {string} md_path
 *  @returns {any[]}
 */
const render_md_inline = (text, md_path) => {
    /** @type {any[]} */
    const out = []
    let i = 0
    let buf = ""
    const flush = () => {
        if (buf !== "") {
            out.push(buf)
            buf = ""
        }
    }
    const n = text.length
    while (i < n) {
        const ch = text[i]
        // Backslash escape
        if (ch === "\\" && i + 1 < n && /[\\`*_{}[\]()#+\-.!~|>]/.test(text[i + 1] ?? "")) {
            buf += text[i + 1]
            i += 2
            continue
        }
        // Inline code
        if (ch === "`") {
            let ticks = 1
            while (i + ticks < n && text[i + ticks] === "`") ticks++
            const delim = "`".repeat(ticks)
            const end = text.indexOf(delim, i + ticks)
            if (end !== -1) {
                flush()
                const code = text.slice(i + ticks, end).replace(/^ (.+) $/, "$1")
                out.push(html`<code>${code}</code>`)
                i = end + ticks
                continue
            }
        }
        // Image ![alt](url)
        if (ch === "!" && text[i + 1] === "[") {
            const close_br = text.indexOf("]", i + 2)
            if (close_br !== -1 && text[close_br + 1] === "(") {
                const close_p = text.indexOf(")", close_br + 2)
                if (close_p !== -1) {
                    const alt = text.slice(i + 2, close_br)
                    const raw_url = text.slice(close_br + 2, close_p).trim().replace(/^<|>$/g, "").split(/\s+/)[0] ?? ""
                    const safe_src = resolve_md_image_src(raw_url, md_path)
                    if (safe_src != null) {
                        flush()
                        out.push(html`<img class="md-inline-img" src=${safe_src} alt=${alt} loading="lazy" />`)
                        i = close_p + 1
                        continue
                    }
                }
            }
        }
        // Link [label](url)
        if (ch === "[") {
            const close_br = text.indexOf("]", i + 1)
            if (close_br !== -1 && text[close_br + 1] === "(") {
                const close_p = text.indexOf(")", close_br + 2)
                if (close_p !== -1) {
                    const label_text = text.slice(i + 1, close_br)
                    const href = text.slice(close_br + 2, close_p).trim().replace(/^<|>$/g, "").split(/\s+/)[0] ?? ""
                    if (is_safe_link(href)) {
                        flush()
                        const external = /^https?:\/\//i.test(href)
                        out.push(
                            html`<a href=${href} target=${external ? "_blank" : undefined} rel=${external ? "noopener noreferrer" : undefined}>
                                ${render_md_inline(label_text, md_path)}
                            </a>`
                        )
                        i = close_p + 1
                        continue
                    }
                }
            }
        }
        // Bold **...** or __...__
        if ((ch === "*" && text[i + 1] === "*") || (ch === "_" && text[i + 1] === "_")) {
            const marker = text.slice(i, i + 2)
            const end = text.indexOf(marker, i + 2)
            if (end > i + 2) {
                flush()
                out.push(html`<strong>${render_md_inline(text.slice(i + 2, end), md_path)}</strong>`)
                i = end + 2
                continue
            }
        }
        // Strikethrough ~~...~~
        if (ch === "~" && text[i + 1] === "~") {
            const end = text.indexOf("~~", i + 2)
            if (end > i + 2) {
                flush()
                out.push(html`<del>${render_md_inline(text.slice(i + 2, end), md_path)}</del>`)
                i = end + 2
                continue
            }
        }
        // Italic *...* or _..._ (avoid splitting snake_case words)
        if (ch === "*" || (ch === "_" && (i === 0 || !/\w/.test(text[i - 1] ?? "")))) {
            const end = text.indexOf(ch, i + 1)
            if (end > i + 1 && text[i + 1] !== " " && (ch === "*" || end + 1 >= n || !/\w/.test(text[end + 1] ?? ""))) {
                flush()
                out.push(html`<em>${render_md_inline(text.slice(i + 1, end), md_path)}</em>`)
                i = end + 1
                continue
            }
        }
        // Bare http(s) URL
        if (ch === "h" && (text.startsWith("https://", i) || text.startsWith("http://", i))) {
            const m = text.slice(i).match(/^https?:\/\/[^\s<>)\]]+/)
            if (m != null) {
                const url = m[0].replace(/[.,;:!?]+$/, "")
                flush()
                out.push(html`<a href=${url} target="_blank" rel="noopener noreferrer">${url}</a>`)
                i += url.length
                continue
            }
        }
        buf += ch
        i++
    }
    flush()
    return out
}

/** @param {string} line */
const split_md_table_row = (line) => {
    const trimmed = line.trim().replace(/^\|/, "").replace(/\|$/, "")
    return trimmed.split("|").map((c) => c.trim())
}

/** @param {{ code: string, lang: string }} props */
const MdCodeBlock = ({ code, lang }) => {
    const [copied, set_copied] = useState(false)
    const copy = useCallback(() => {
        navigator.clipboard?.writeText(code).then(
            () => {
                set_copied(true)
                setTimeout(() => set_copied(false), 1200)
            },
            () => {}
        )
    }, [code])
    return html`<div class="md-code-block">
        <div class="md-code-head">
            <span class="md-code-lang">${lang || "code"}</span>
            <button type="button" class="text-button md-code-copy" onClick=${copy}>${copied ? "Copied" : "Copy"}</button>
        </div>
        <pre><code>${code}</code></pre>
    </div>`
}

/** Render a Markdown document into safe Preact VNodes.
 *  @param {string} src
 *  @param {string} md_path
 *  @returns {any[]}
 */
const render_markdown_blocks = (src, md_path) => {
    const lines = src.replace(/\r\n?/g, "\n").split("\n")
    /** @type {any[]} */
    const blocks = []
    let i = 0
    const n = lines.length

    while (i < n) {
        const line = lines[i] ?? ""
        if (line.trim() === "") {
            i++
            continue
        }
        // Fenced code block
        const fence = line.match(/^(\s*)(`{3,}|~{3,})(.*)$/)
        if (fence != null) {
            const marker = fence[2] ?? "```"
            const lang = (fence[3] ?? "").trim().split(/\s+/)[0] ?? ""
            const body = []
            i++
            while (i < n) {
                const l = lines[i] ?? ""
                if (new RegExp(`^\\s*${marker[0]}{${marker.length},}\\s*$`).test(l)) {
                    i++
                    break
                }
                body.push(l)
                i++
            }
            blocks.push(html`<${MdCodeBlock} key=${blocks.length} code=${body.join("\n")} lang=${lang} />`)
            continue
        }
        // ATX Heading
        const head = line.match(/^(#{1,6})\s+(.*?)\s*#*$/)
        if (head != null) {
            const lvl = (head[1] ?? "#").length
            const inner = render_md_inline(head[2] ?? "", md_path)
            if (lvl === 1) blocks.push(html`<h1 key=${blocks.length}>${inner}</h1>`)
            else if (lvl === 2) blocks.push(html`<h2 key=${blocks.length}>${inner}</h2>`)
            else if (lvl === 3) blocks.push(html`<h3 key=${blocks.length}>${inner}</h3>`)
            else if (lvl === 4) blocks.push(html`<h4 key=${blocks.length}>${inner}</h4>`)
            else if (lvl === 5) blocks.push(html`<h5 key=${blocks.length}>${inner}</h5>`)
            else blocks.push(html`<h6 key=${blocks.length}>${inner}</h6>`)
            i++
            continue
        }
        // Horizontal rule
        if (/^\s*(?:[-*_]\s*){3,}$/.test(line)) {
            blocks.push(html`<hr key=${blocks.length} />`)
            i++
            continue
        }
        // Blockquote
        if (/^\s*>/.test(line)) {
            const q = []
            while (i < n && /^\s*>/.test(lines[i] ?? "")) {
                q.push((lines[i] ?? "").replace(/^\s*>\s?/, ""))
                i++
            }
            blocks.push(html`<blockquote key=${blocks.length}>${render_markdown_blocks(q.join("\n"), md_path)}</blockquote>`)
            continue
        }
        // GFM pipe table
        if (line.includes("|") && i + 1 < n && /^\s*\|?\s*:?-{3,}:?\s*(?:\|\s*:?-{3,}:?\s*)+\|?\s*$/.test(lines[i + 1] ?? "")) {
            const header_cells = split_md_table_row(line)
            const aligns = split_md_table_row(lines[i + 1] ?? "").map((s) =>
                s.startsWith(":") && s.endsWith(":") ? "center" : s.endsWith(":") ? "right" : "left"
            )
            i += 2
            /** @type {string[][]} */
            const body_rows = []
            while (i < n && (lines[i] ?? "").includes("|") && (lines[i] ?? "").trim() !== "") {
                body_rows.push(split_md_table_row(lines[i] ?? ""))
                i++
            }
            blocks.push(
                html`<div class="md-table-wrap" key=${blocks.length}>
                    <table class="md-table">
                        <thead>
                            <tr>
                                ${header_cells.map((c, ci) => html`<th style=${{ textAlign: aligns[ci] ?? "left" }}>${render_md_inline(c, md_path)}</th>`)}
                            </tr>
                        </thead>
                        <tbody>
                            ${body_rows.map(
                                (r, ri) => html`<tr key=${ri}>
                                    ${header_cells.map((_, ci) => html`<td style=${{ textAlign: aligns[ci] ?? "left" }}>${render_md_inline(r[ci] ?? "", md_path)}</td>`)}
                                </tr>`
                            )}
                        </tbody>
                    </table>
                </div>`
            )
            continue
        }
        // Unordered or task list
        if (/^\s*[-*+]\s+/.test(line)) {
            /** @type {any[]} */
            const items = []
            while (i < n && /^\s*[-*+]\s+/.test(lines[i] ?? "")) {
                const raw = (lines[i] ?? "").replace(/^\s*[-*+]\s+/, "")
                const task = raw.match(/^\[([ xX])\]\s+(.*)$/)
                if (task != null) {
                    const checked = (task[1] ?? "").toLowerCase() === "x"
                    items.push(
                        html`<li class="md-task-item">
                            <input type="checkbox" checked=${checked} disabled />
                            <span>${render_md_inline(task[2] ?? "", md_path)}</span>
                        </li>`
                    )
                } else {
                    items.push(html`<li>${render_md_inline(raw, md_path)}</li>`)
                }
                i++
            }
            blocks.push(html`<ul key=${blocks.length}>${items}</ul>`)
            continue
        }
        // Ordered list
        if (/^\s*\d+\.\s+/.test(line)) {
            /** @type {any[]} */
            const items = []
            while (i < n && /^\s*\d+\.\s+/.test(lines[i] ?? "")) {
                items.push(html`<li>${render_md_inline((lines[i] ?? "").replace(/^\s*\d+\.\s+/, ""), md_path)}</li>`)
                i++
            }
            blocks.push(html`<ol key=${blocks.length}>${items}</ol>`)
            continue
        }
        // Paragraph (stops on blank line or start of another block construct)
        const para = [line]
        i++
        while (
            i < n &&
            (lines[i] ?? "").trim() !== "" &&
            !/^(\s*)(`{3,}|~{3,})/.test(lines[i] ?? "") &&
            !/^#{1,6}\s+/.test(lines[i] ?? "") &&
            !/^\s*>/.test(lines[i] ?? "") &&
            !/^\s*[-*+]\s+/.test(lines[i] ?? "") &&
            !/^\s*\d+\.\s+/.test(lines[i] ?? "") &&
            !/^\s*(?:[-*_]\s*){3,}$/.test(lines[i] ?? "")
        ) {
            para.push(lines[i] ?? "")
            i++
        }
        blocks.push(html`<p key=${blocks.length}>${render_md_inline(para.join(" "), md_path)}</p>`)
    }
    return blocks
}

/** @param {{ path: string, label?: string, text: string, mode_switch?: any, on_reload?: () => void }} props */
export const MarkdownViewer = ({ path, label, text, mode_switch = null, on_reload }) => {
    const rendered = useMemo(() => render_markdown_blocks(text, path), [text, path])
    return html`<div class="file-pane viewer-pane">
        <div class="file-toolbar">
            <span class="file-path" title=${path}>${label ?? path}</span>
            ${mode_switch}
            <${ViewerActions} path=${path} on_reload=${on_reload} show_external=${false} show_download=${true} />
        </div>
        <div class="viewer-body viewer-md-scroll">
            <article class="viewer-md-doc">${rendered}</article>
        </div>
    </div>`
}

// =================================================================================================
// 7. Sandboxed HTML preview (opaque null origin — scripts work, SpaceStation origin is unreachable)
// =================================================================================================

/** @param {{ path: string, label?: string, text: string, mode_switch?: any, on_reload?: () => void }} props */
export const HtmlViewer = ({ path, label, text, mode_switch = null, on_reload }) => html`<div class="file-pane viewer-pane">
    <div class="file-toolbar">
        <span class="file-path" title=${path}>${label ?? path}</span>
        <span class="viewer-meta">Sandboxed preview</span>
        ${mode_switch}
        <${ViewerActions} path=${path} on_reload=${on_reload} show_external=${false} show_download=${true} />
    </div>
    <div class="viewer-body viewer-pdf-body">
        <iframe class="viewer-html-frame" sandbox="allow-scripts" srcdoc=${text} title=${file_basename(path)}></iframe>
    </div>
</div>`

// =================================================================================================
// 8. Collapsible JSON tree inspector
// =================================================================================================

const JSON_PAGE_LIMIT = 200

/** @param {any} val @param {string} q */
const json_matches = (val, q) => {
    if (q === "") return true
    if (val === null || typeof val !== "object") return String(val).toLowerCase().includes(q)
    if (Array.isArray(val)) return val.some((v) => json_matches(v, q))
    return Object.entries(val).some(([k, v]) => k.toLowerCase().includes(q) || json_matches(v, q))
}

/** @param {{ name?: string, value: any, depth: number, expand_gen: number, expand_open: boolean, filter: string }} props */
const JsonNode = ({ name, value, depth, expand_gen, expand_open, filter }) => {
    const is_arr = Array.isArray(value)
    const is_obj = value !== null && typeof value === "object"
    const [open, set_open] = useState(depth < 2)
    const [limit, set_limit] = useState(JSON_PAGE_LIMIT)

    useEffect(() => {
        if (expand_gen > 0) set_open(expand_open ? depth < 6 : depth === 0)
    }, [expand_gen, expand_open, depth])

    useEffect(() => {
        if (filter !== "" && depth < 5) set_open(true)
    }, [filter, depth])

    if (!is_obj) {
        const cls = value === null ? "jn-null" : typeof value === "string" ? "jn-str" : typeof value === "number" ? "jn-num" : "jn-bool"
        const shown = typeof value === "string" ? JSON.stringify(value) : String(value)
        return html`<div class="jn-row" style=${{ paddingLeft: `${depth * 16}px` }}>
            ${name != null ? html`<span class="jn-key">${name}</span><span class="jn-colon">: </span>` : null}
            <span class=${cls}>${shown}</span>
        </div>`
    }

    const entries = is_arr ? value.map((v, idx) => [String(idx), v]) : Object.entries(value)
    const visible_entries = filter === "" ? entries : entries.filter(([k, v]) => k.toLowerCase().includes(filter) || json_matches(v, filter))
    const shown_entries = visible_entries.slice(0, limit)
    const summary = is_arr ? `[${entries.length}]` : `{${entries.length}}`

    return html`<div class="jn-branch">
        <div class="jn-row jn-toggle" style=${{ paddingLeft: `${depth * 16}px` }} onClick=${() => set_open((o) => !o)}>
            <span class="jn-caret" aria-hidden="true">${open ? "▾" : "▸"}</span>
            ${name != null ? html`<span class="jn-key">${name}</span><span class="jn-colon">: </span>` : null}
            <span class="jn-summary">${summary}</span>
        </div>
        ${open
            ? html`<div class="jn-children">
                  ${shown_entries.map(
                      ([k, v]) =>
                          html`<${JsonNode} key=${k} name=${k} value=${v} depth=${depth + 1} expand_gen=${expand_gen} expand_open=${expand_open} filter=${filter} />`
                  )}
                  ${visible_entries.length > limit
                      ? html`<button
                            type="button"
                            class="text-button jn-more"
                            style=${{ marginLeft: `${(depth + 1) * 16}px` }}
                            onClick=${() => set_limit((l) => l + JSON_PAGE_LIMIT)}
                        >
                            Show ${Math.min(JSON_PAGE_LIMIT, visible_entries.length - limit)} more (${visible_entries.length - limit} remaining)
                        </button>`
                      : null}
              </div>`
            : null}
    </div>`
}

/** @param {{ path: string, label?: string, text: string, mode_switch?: any, on_reload?: () => void }} props */
export const JsonViewer = ({ path, label, text, mode_switch = null, on_reload }) => {
    const [filter, set_filter] = useState("")
    const [expand_state, set_expand_state] = useState({ gen: 0, open: true })

    const parsed = useMemo(() => {
        try {
            return { ok: true, value: JSON.parse(text), error: "" }
        } catch (e) {
            return { ok: false, value: null, error: String(e?.message ?? e) }
        }
    }, [text])

    const q = filter.trim().toLowerCase()

    return html`<div class="file-pane viewer-pane">
        <div class="file-toolbar">
            <span class="file-path" title=${path}>${label ?? path}</span>
            <input
                type="search"
                class="viewer-filter-input"
                placeholder="Filter keys / values…"
                value=${filter}
                onInput=${(/** @type {Event} */ e) => set_filter(/** @type {HTMLInputElement} */ (e.currentTarget).value)}
                aria-label="Filter JSON tree"
            />
            <div class="viewer-controls">
                <button type="button" class="text-button viewer-ctrl-btn" onClick=${() => set_expand_state((s) => ({ gen: s.gen + 1, open: true }))}>Expand</button>
                <button type="button" class="text-button viewer-ctrl-btn" onClick=${() => set_expand_state((s) => ({ gen: s.gen + 1, open: false }))}>Collapse</button>
            </div>
            ${mode_switch}
            <${ViewerActions} path=${path} on_reload=${on_reload} show_external=${false} show_download=${true} />
        </div>
        <div class="viewer-body viewer-json-body">
            ${!parsed.ok
                ? html`<${ViewerNotice} path=${path} title="Invalid JSON" detail=${parsed.error} />`
                : html`<div class="viewer-json-tree">
                      <${JsonNode} value=${parsed.value} depth=${0} expand_gen=${expand_state.gen} expand_open=${expand_state.open} filter=${q} />
                  </div>`}
        </div>
    </div>`
}

// =================================================================================================
// 9. Clean Binary / Oversized File Fallback Card
// =================================================================================================

/** @param {{ path: string, label?: string, reason?: string, on_reload?: () => void }} props */
export const BinaryFallbackCard = ({ path, label, reason, on_reload }) => {
    const [rev, set_rev] = useState(0)
    const { meta, legacy_server } = useFileMeta(path, rev, true)
    const name = file_basename(path)
    const fi = file_icon(name)
    const reload = useCallback(() => {
        set_rev((n) => n + 1)
        on_reload?.()
    }, [on_reload])

    const details = [meta?.mime, meta != null ? format_bytes(meta.size) : ""].filter(Boolean).join(" · ")
    const message =
        reason && reason.includes("2 MB")
            ? `This file is ${meta != null ? format_bytes(meta.size) : "over 2 MB"}, above the 2 MB inline editor limit.`
            : "This is a binary file and cannot be edited as plain text."

    return html`<div class="file-pane viewer-pane">
        <div class="file-toolbar">
            <span class="file-path" title=${path}>${label ?? path}</span>
            ${meta != null ? html`<span class="viewer-meta">${format_bytes(meta.size)}</span>` : null}
            <${ViewerActions} path=${path} on_reload=${reload} show_external=${false} show_download=${!legacy_server} />
        </div>
        <div class="viewer-body viewer-center">
            <div class="viewer-card">
                <div class="viewer-card-icon ${fi.kind}"><${Ico} id=${fi.icon} /></div>
                <div class="viewer-card-title">${name}</div>
                ${details !== "" ? html`<div class="viewer-card-sub">${details}</div>` : null}
                <p class="viewer-card-detail">${message}</p>
                <div class="viewer-card-actions">
                    ${!legacy_server
                        ? html`<a class="text-button primary" href=${file_download_url(path)} download=${name}>Download</a>`
                        : null}
                    <button type="button" class="text-button" onClick=${reload}>Reload</button>
                </div>
            </div>
        </div>
    </div>`
}
