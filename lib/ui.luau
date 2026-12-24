--!strict
-- The console block: one page managing this host's Android virtual devices.
--
--   head row   Emulators  2 running                    [Setup incomplete] [↻ r] [New n]
--   tabs       Devices 12 · System images · Setup
--   view       Devices: toolbar (description, All | Android) + device table, the selected
--              device's card beside it, or under it when narrow (facts, actions, the live screen)
--              System images: Android system images (download/delete)
--              Setup: what the Android toolchain needs, with fix buttons, and the plugin's settings
--   dock       confirm strip (delete/wipe), job progress, key legend
--   layer      sheets: new Android device; one-line prompts
--
-- Everything shown comes from `store`; this module keeps only per-block view state (tab,
-- selection, open sheet) and turns keys and events into store actions.

local types = require("./types")
local util = require("./util")
local field = require("./field")
local store = require("./store")
local bridge = require("./bridge")
local android = require("./android")
local apksim = require("./apksim")

local ui = tern.ui
local N = ui.node

local M = {}

type SetupRow = { id: string, label: string, ok: boolean, detail: string, action: string? }
type Field = field.Field

type View = "devices" | "images" | "apps" | "setup"

type AndroidSheet = {
	kind: "android",
	profile: string?,
	image: string?,
	ram: string,
	storage: string,
	name: Field,
	-- The user typed a name: stop deriving it from the profile and image.
	touched: boolean,
	error: string?,
}

type Sheet = AndroidSheet

-- A one-line question: rename, open a link, choose a folder.
type Prompt = {
	what: "rename" | "url" | "sdk" | "avd_home" | "shots",
	target: string?,
	input: Field,
	error: string?,
}

-- Choosing an .apk on this host: Tern's block API has no native file dialog, so the picker is a
-- folder browser over `tern.fs.list`. It serves both `Install APK…` (a running device) and
-- `Add APK…` (apksim's catalog).
type Picker = {
	what: "install" | "apksim",
	target: string?,
	dir: string,
	dirs: { string },
	files: { string },
	sel: number,
	error: string?,
}

type Confirm = {
	what: "delete" | "wipe" | "delete_image",
	target: string,
	name: string,
}

export type State = {
	cx: BlockCx,
	view: View,
	selected: string?,
	image_sel: string?,
	image_filter: string,
	app_sel: string?,
	sheet: Sheet?,
	prompt: Prompt?,
	picker: Picker?,
	confirm: Confirm?,
}

local VIEWS: { View } = { "devices", "images", "apps", "setup" }

local SHEET_NAME_ID = "layer.sheet.name.input"
local PROMPT_ID = "layer.prompt.value.input"

-- ---------------------------------------------------------------- small helpers

local function span(t: string, s: string?): Span
	return ui.span(t, s)
end

local function text(spans: Spans, key: string?): Node
	local n = ui.text(spans)
	if key then
		n.p = n.p or {}
		;(n.p :: any).key = key
	end
	return n
end

local function muted(t: string, key: string?): Node
	return text({ span(t, "muted") }, key)
end

local function btn(label: string, act: string, props: { [string]: any }?): Node
	local p: { [string]: any } = props or {}
	p.actions = { click = act }
	return ui.button(label, p :: any)
end

local function new_field(s: string): Field
	return { text = s, cursor = utf8.len(s) or #s }
end

local function frame_focus(cx: BlockCx, id: string?)
	pcall(function()
		cx:frame({ { "focus", if id then id else tern.json.null } :: { any } })
	end)
end

-- "2048" (MB) / "2G" / "2048M" → bytes; `unit` is the multiplier of a bare number.
local function parse_size(v: string?, unit: number): number?
	if v == nil then
		return nil
	end
	local num, suffix = string.match(util.trim(v), "^([%d%.]+)%s*([KkMmGgTt]?)[Bb]?$")
	local n = if num then tonumber(num) else nil
	if n == nil then
		return nil
	end
	local mult = ({ k = 1024, m = 1024 ^ 2, g = 1024 ^ 3, t = 1024 ^ 4 })[string.lower(suffix or "")]
	return n * (mult or unit)
end

local function avd_name(d: types.Device): string
	return string.sub(d.id, #"android:" + 1)
end

-- ---------------------------------------------------------------- device words

local function state_tone(d: types.Device): string
	if not d.available then
		return "error"
	elseif d.state == "on" then
		return "success"
	elseif d.state == "booting" or d.state == "stopping" then
		return "pending"
	end
	return "neutral"
end

local function state_word(d: types.Device): Span
	if not d.available then
		return span("Unavailable", "error")
	elseif d.state == "on" then
		return span("Running", "success")
	elseif d.state == "booting" then
		return span("Starting…", "pending")
	elseif d.state == "stopping" then
		return span("Stopping…", "pending")
	end
	return span("Stopped", "muted")
end

local function os_spans(d: types.Device): { Span }
	if d.api then
		return { span(d.os), span("  API " .. tostring(d.api), "muted") }
	end
	return { span(d.os) }
end


local function screen_text(sc: { w: number, h: number, dpi: number? }?): string?
	if sc == nil then
		return nil
	end
	local s = tostring(sc.w) .. " × " .. tostring(sc.h)
	if sc.dpi then
		s ..= " · " .. tostring(sc.dpi) .. " dpi"
	end
	return s
end

-- ---------------------------------------------------------------- state

local function selected(state: State): types.Device?
	local d = store.device(state.selected)
	if d then
		return d
	end
	local list = store.devices()
	if #list > 0 then
		state.selected = list[1].id
		return list[1]
	end
	return nil
end

local function move_selection(state: State, step: number)
	local list = store.devices()
	if #list == 0 then
		return
	end
	local at = 0
	for i, d in list do
		if d.id == state.selected then
			at = i
			break
		end
	end
	local next_i = math.clamp(if at == 0 then 1 else at + step, 1, #list)
	state.selected = list[next_i].id
end

-- The catalogs as loaded so far (empty until the first load).
local function all_images(): { types.Image }
	local list = store.images()
	return list or {}
end

local function all_profiles(): { types.Profile }
	local list = store.profiles()
	return list or {}
end

-- Android images of the image view, filtered.
local function shown_images(state: State): { types.Image }
	local list = all_images()
	local out: { types.Image } = {}
	for _, img in list do
		local keep = true
		if state.image_filter == "common" then
			-- Installed ones, and stable phone images with Google services from Android 11 on.
			keep = img.installed
				or img.recommended == true
				or (
					img.family == "phone"
					and img.api >= 30
					and (img.tag == "google_apis_playstore" or img.tag == "google_apis")
					and not android.is_preview(img)
				)
		elseif state.image_filter == "installed" then
			keep = img.installed
		end
		if keep then
			table.insert(out, img)
		end
	end
	return out
end

-- Environment problems worth a badge in the head row.
local function setup_problems(): number
	local n = 0
	for _, row in android.setup(store.sdk()) do
		if not row.ok then
			n += 1
		end
	end
	return n
end

-- ---------------------------------------------------------------- head and tabs

local function head(state: State): Node
	local running = 0
	for _, d in store.devices() do
		if d.state == "on" then
			running += 1
		end
	end
	local title: { Span } = { span("Emulators", "title") }
	if running > 0 then
		table.insert(title, span("   " .. tostring(running) .. " running", "success"))
	end
	local ends: { Node } = {}
	local problems = setup_problems()
	if problems > 0 and state.view ~= "setup" then
		table.insert(ends, btn("Setup incomplete " .. tostring(problems), "goto_setup", {
			key = "problems",
			icon = "warn",
			tone = "warning",
			variant = "quiet",
			title = "See what is missing",
		}))
	end
	table.insert(ends, btn("", "refresh", { key = "refresh", icon = "repeat", keys = { "r" }, variant = "quiet", title = "Refresh" }))
	table.insert(ends, btn("New", "new", { key = "new", icon = "plus", keys = { "n" } }))
	return N("row", { key = "head", justify = "between", align = "center" }, {
		text(title, "title"),
		N("row", { key = "end", gap = "sm", align = "center" }, ends),
	})
end

local function nav(state: State): Node
	local count = #store.devices()
	local installed = 0
	if store.images() == nil then
		installed = #android.installed_images(store.sdk())
	else
		for _, img in all_images() do
			if img.installed then
				installed += 1
			end
		end
	end
	local apk_count = #store.apksim().apps
	return N("tabs", {
		key = "nav",
		active = state.view,
		items = {
			{ id = "devices", label = "Devices", badge = tostring(count) },
			{ id = "images", label = "System images", badge = tostring(installed) },
			{ id = "apps", label = "Apps", badge = tostring(apk_count) },
			{ id = "setup", label = "Setup" },
		} :: { any },
	})
end

-- ---------------------------------------------------------------- devices view

local function device_rows(state: State): { any }
	local rows: { any } = {}
	for _, d in store.devices() do
		local menu: { string }
		if not d.available then
			menu = { "Delete" }
		elseif d.state == "off" then
			menu = { "Start", "Cold boot", "Rename", "Wipe data", "Delete" }
		elseif d.state == "on" then
			menu = { "Open beside", "Screenshot", "Stop" }
		else
			menu = {}
		end
		table.insert(rows, {
			id = d.id,
			menu = menu,
			title = d.error,
			cells = {
				name = { text = d.name, dot = state_tone(d) },
				os = os_spans(d),
				model = { span(d.model, "muted") },
				state = { state_word(d) },
				size = if d.size then util.size(d.size) else { span("—", "muted") },
			},
		})
	end
	return rows
end

local function device_table(state: State): Node
	local empty = if store.sdk().root then "No Android virtual devices yet; press n to create one" else "No Android SDK found; install it on the Setup tab"
	return N("table", {
		key = "table",
		selectable = true,
		selected = state.selected,
		empty = empty,
		cols = {
			{ id = "name", head = "Device", grow = 1, priority = 9 },
			{ id = "os", head = "System", priority = 7 },
			{ id = "model", head = "Model", priority = 3 },
			{ id = "state", head = "State", priority = 8 },
			{ id = "size", head = "Size", align = "end", mono = true, priority = 2 },
		} :: { any },
		rows = device_rows(state),
	})
end

-- The line above the device table: how many there are, and where they live.
local function devices_bar(): Node
	local na = #store.devices()
	local about = "Android Studio's virtual devices (AVD) · " .. util.tilde(store.sdk().avd_home)
	return N("row", { key = "bar", justify = "between", align = "center", gap = "sm", wrap = true }, {
		muted(if na == 1 then "1 device" else tostring(na) .. " devices", "count"),
		muted(about, "about"),
	})
end

-- What the table row doesn't already say (its name, system, model, state and size).
local function facts(d: types.Device): Node
	local items: { { Spans } } = {}
	local function add(label: string, value: Spans)
		table.insert(items, { label :: Spans, value })
	end
	if d.serial then
		add("Serial", { span(d.serial, "mono") })
	end
	local sys: { Span } = {}
	if d.tag then
		table.insert(sys, span(d.tag))
	end
	if d.abi then
		table.insert(sys, span((if #sys > 0 then " · " else "") .. d.abi, "mono"))
	end
	if #sys > 0 then
		add("Image", sys)
	end
	local sc = screen_text(d.screen)
	if sc then
		add("Screen", sc)
	end
	local cfg = android.config(store.sdk(), avd_name(d))
	if cfg then
		local ram = parse_size(cfg["hw.ramSize"], 1024 ^ 2)
		local disk = parse_size(cfg["disk.dataPartition.size"], 1)
		local parts: { string } = {}
		if ram then
			table.insert(parts, "RAM " .. util.size(ram))
		end
		if disk then
			table.insert(parts, "Storage " .. util.size(disk))
		end
		if #parts > 0 then
			add("Config", table.concat(parts, " · "))
		end
	end
	if d.last_used then
		add("Last used", util.ago(tern.now(), d.last_used * 1000))
	end
	if d.path then
		add("Location", { ui.path(d.path) })
	end
	if d.error then
		add("Problem", { span(d.error, "error") })
	end
	local n = ui.kv(items)
	;(n.p :: any).key = "facts"
	return n
end

local function more_menu(d: types.Device): Node
	local items: { any } = {}
	if d.state == "on" then
		table.insert(items, { id = "url", label = "Open link…", icon = "link", keys = { "u" } })
		table.insert(items, { id = "dark", label = "Dark mode", icon = "moon" })
		table.insert(items, { id = "light", label = "Light mode", icon = "sun" })
	elseif d.state == "off" then
		table.insert(items, { id = "rename", label = "Rename…", icon = "pen", keys = { "e" } })
		table.insert(items, { id = "start_window", label = "Start with its own window", icon = "monitor" })
		table.insert(items, { id = "start_wipe", label = "Factory reset and start", icon = "revert" })
	end
	if d.path then
		table.insert(items, { id = "copy_path", label = "Copy path", icon = "clipboard" })
	end
	return N("menu", { key = "more", icon = "more", size = "sm", title = "More actions", align = "end", items = items })
end

local primary: (d: types.Device) -> Node?

-- Every action in one row, the main one first.
local function actions_row(d: types.Device): Node
	local row: { Node } = {}
	local p = primary(d)
	if p then
		table.insert(row, p)
	end
	if d.state == "on" then
		table.insert(row, btn("Stop", "stop", { key = "stop", size = "sm", icon = "power", keys = { "s" } }))
		table.insert(row, btn("Screenshot", "shot", { key = "shot", size = "sm", icon = "image", keys = { "p" } }))
		table.insert(row, btn("Install APK…", "install", {
			key = "install",
			size = "sm",
			icon = "download",
			keys = { "i" },
		}))
	elseif d.state == "off" then
		if d.available then
			table.insert(row, btn("Cold boot", "cold", { key = "cold", size = "sm", icon = "repeat", keys = { "c" } }))
		end
		if d.available then
			table.insert(row, btn("Wipe data", "wipe", {
				key = "wipe",
				size = "sm",
				icon = "eraser",
				keys = { "w" },
			}))
		end
		table.insert(row, btn("Delete", "delete", { key = "delete", size = "sm", icon = "trash", variant = "danger", keys = { "d" } }))
	end
	table.insert(row, more_menu(d))
	return N("row", { key = "actions", gap = "sm", wrap = true }, row)
end

primary = function(d: types.Device): Node?
	if not d.available then
		return btn("Download the required image", "fix_image", { key = "primary", size = "sm", variant = "primary", icon = "download" })
	elseif d.state == "off" then
		return btn("Start", "start", { key = "primary", size = "sm", variant = "primary", icon = "play", keys = { "enter" } })
	elseif d.state == "booting" then
		return btn("Starting…", "noop", { key = "primary", size = "sm", variant = "primary", busy = true })
	elseif d.state == "stopping" then
		return btn("Stopping…", "noop", { key = "primary", size = "sm", busy = true })
	end
	return btn("Open beside", "beside", {
		key = "primary",
		size = "sm",
		variant = "primary",
		icon = "dock-right",
		keys = { "enter" },
		disabled = if bridge.base() == nil then "The screen component is not ready yet" else false,
	})
end

-- The selected device's pane of the split: a bare card (the split frames it).
local function detail(d: types.Device?): Node
	if d == nil then
		return ui.card("No device selected", { muted("Select a device in the list", "hint") }, {
			key = "detail",
			variant = "bare",
		} :: any)
	end
	local children: { Node } = { actions_row(d) }
	local props: { [string]: any } = {
		key = "detail",
		icon = "mi-android",
		meta = d.os,
		variant = "bare",
	}
	local pend = store.pending(d.id)
	if d.state == "booting" then
		local since = if pend then pend.since else nil
		local label: { Span } = { span("Starting " .. d.name .. "…", "muted") }
		if since then
			table.insert(label, span("  " .. util.duration(tern.now() - since), "muted mono"))
		end
		local bar = ui.progress(nil, label)
		;(bar.p :: any).key = "boot"
		table.insert(children, bar)
	end
	table.insert(children, facts(d))
	return ui.card(d.name, children, props :: any)
end

local function devices_view(state: State): Node
	local d = selected(state)
	local top: { Node } = { devices_bar() }
	local list: Node
	if #store.devices() == 0 then
		list = N("empty", {
			key = "table",
			icon = "vibrate",
			title = "No virtual devices yet",
			text = "Create an Android virtual device to start it here and use it right in Tern",
		}, {
			btn("New", "new", { key = "new", variant = "primary", icon = "plus", keys = { "n" } }),
		})
	else
		list = device_table(state)
	end
	-- The line above, then list and detail in one framed split the user can resize: side by
	-- side when wide, stacked (list on top) when narrow. The split grows to the block's height and
	-- each pane scrolls on its own, so neither spills out of the frame or pushes the other away.
	local wide = state.cx.cols >= 110
	table.insert(top, N("split", {
		key = "panes",
		dir = if wide then "row" else "col",
		variant = "hairline",
		grow = 1,
		sizes = if wide then { 0.62, 0.38 } else { 0.5, 0.5 },
		min = if wide then { "48ch", "36ch" } else { "4lines", "6lines" },
	}, {
		list,
		detail(d),
	}))
	return N("col", { key = "devices", gap = "sm", grow = 1 }, top)
end

-- ---------------------------------------------------------------- images view

local function image_rows(state: State): { any }
	local rows: { any } = {}
	for _, img in shown_images(state) do
		local job = store.job_for(img.id)
		local act: any
		if job then
			act = { meter = { value = job.progress or 0, tone = "accent", title = job.sub or "Downloading" } }
		elseif img.installed then
			act = { badge = { text = "Downloaded", tone = "success" } }
		else
			act = { button = { text = "Download", act = "download", icon = "download" } }
		end
		local label: { Span } = { span(img.version), span("  " .. img.tag_display, "muted") }
		if img.recommended then
			table.insert(label, span("  Recommended", "accent"))
		end
		table.insert(rows, {
			id = img.id,
			menu = if img.installed then { "Delete image" } else { "Download" },
			title = img.id,
			cells = {
				name = label,
				api = img.api_str,
				abi = { span(img.abi, "muted") },
				size = if img.size then util.size(img.size) else { span("—", "muted") },
				act = act,
			},
		})
	end
	return rows
end

local function android_images(state: State): { Node }
	local sdk = store.sdk()
	local list, err, loading = store.images()
	local out: { Node } = {}
	local about = "System images managed by sdkmanager · " .. (if sdk.root then util.tilde(sdk.root) else "No SDK found")
	table.insert(out, N("row", { key = "abar", justify = "between", align = "center" }, {
		text({ span("Android system images", "strong"), span("   " .. about, "muted") }, "about"),
		N("row", { key = "end", gap = "sm", align = "center" }, {
			N("tabs", {
				key = "afilter",
				variant = "segmented",
				active = state.image_filter,
				items = {
					{ id = "common", label = "Common" },
					{ id = "all", label = "All" },
					{ id = "installed", label = "Downloaded" },
				},
			}),
			btn("Refresh", "reload_images", { key = "reload", icon = "repeat", size = "sm", busy = loading }),
		}),
	}))
	if sdk.root == nil then
		table.insert(out, N("empty", {
			key = "atable",
			icon = "mi-android",
			title = "No Android SDK found",
			text = "Install Android Studio, or install the official command-line tools from the Setup tab",
		}, { btn("Go to Setup", "goto_setup", { key = "go", variant = "primary" }) }))
		return out
	end
	if err and sdk.sdkmanager == nil then
		table.insert(out, N("empty", {
			key = "anotice",
			variant = "inline",
			icon = "wrench",
			title = "Command-line tools required",
			text = "Listing and downloading system images requires the official sdkmanager; only downloaded images are listed below",
		}, { btn("Install command-line tools", "setup:cmdline-tools", { key = "fix", variant = "primary", icon = "download" }) }))
	elseif err then
		table.insert(out, ui.card("Could not fetch the downloadable images", {
			btn("Retry", "reload_images", { key = "end", size = "sm", icon = "repeat" }),
			ui.code(err),
		}, { key = "aerr", tone = "error", icon = "warn", ["end"] = "main.images.aerr.end" }))
	end
	if loading and (list == nil or #list == 0) then
		table.insert(out, N("shimmer", { key = "atable", text = "Fetching the downloadable images from sdkmanager…" }))
		return out
	end
	table.insert(out, N("table", {
		key = "atable",
		selectable = true,
		selected = state.image_sel,
		empty = if state.image_filter == "installed" then "No system images downloaded yet" else "No system images available",
		cols = {
			{ id = "name", head = "Image", grow = 1, priority = 9 },
			{ id = "api", head = "API", align = "end", mono = true, priority = 8 },
			{ id = "abi", head = "ABI", priority = 2 },
			{ id = "size", head = "Size", align = "end", mono = true, priority = 5 },
			{ id = "act", head = "", align = "end", priority = 7 },
		} :: { any },
		rows = image_rows(state),
	}))
	if list and #list > 0 and loading then
		table.insert(out, muted("Refreshing the list…", "aloading"))
	end
	return out
end

local function images_view(state: State): Node
	store.load_images(false)
	return N("col", { key = "images", gap = "sm" }, android_images(state))
end

-- ---------------------------------------------------------------- apps view (apksim)

-- apksim's own state as one word, and the tone it shows in.
local function apksim_word(st: apksim.Status): (string, string)
	if st.status == "ready" then
		local sessions = if st.sessions == 1 then "1 session" else tostring(st.sessions) .. " sessions"
		return "Running · " .. sessions, "success"
	elseif st.status == "starting" then
		return "Starting…", "warning"
	elseif st.status == "error" then
		return "Not available", "error"
	end
	return "Stopped", "muted"
end

local function app_rows(state: State): { any }
	local flows = store.apksim_flows()
	local run = store.apksim_flow_run()
	local rows: { any } = {}
	for _, app in store.apksim().apps do
		-- Each flow is one menu entry; picking it runs `apksim maestro` against this app's APK.
		local menu: { string } = {}
		for _, f in flows do
			table.insert(menu, "Run " .. string.gsub(util.basename(f), "%.ya?ml$", ""))
		end
		table.insert(menu, "Remove")
		table.insert(rows, {
			id = app.path,
			menu = menu,
			title = app.path,
			cells = {
				name = { text = app.name, dot = if app.id then "success" else "muted" },
				path = { span(util.tilde(util.dirname(app.path)), "muted") },
				act = if run and run.app == app.path
					then { span("Running " .. util.basename(run.flow) .. "…", "muted") }
					elseif app.id
					then { button = { text = "Open", act = "apksim:open", icon = "play" } }
					else { span("Starts with the server", "muted") },
			},
		})
	end
	return rows
end

-- The engine's card: state, runtime, and the controls that start or stop it.
local function apksim_card(state: State): Node
	local st = store.apksim()
	local word, tone = apksim_word(st)
	local ends: { Node } = {}
	if st.status == "ready" then
		table.insert(ends, btn("Open catalog", "apksim:catalog", { key = "catalog", icon = "dock-right", title = "The server's own page: sessions, devices, uploads" }))
		table.insert(ends, btn("Restart", "apksim:restart", { key = "restart", icon = "repeat", variant = "quiet" }))
		table.insert(ends, btn("Stop", "apksim:stop", { key = "stop", icon = "square", variant = "quiet" }))
	elseif st.status == "starting" then
		table.insert(ends, btn("Starting…", "noop", { key = "wait", icon = "hourglass", busy = true }))
	else
		table.insert(ends, btn(if st.status == "error" then "Retry" else "Start", "apksim:start", { key = "start", icon = "play", variant = "primary" }))
	end
	table.insert(ends, btn("Add APK…", "apksim:add", { key = "add", icon = "plus", size = "sm" }))
	local items: { { Spans } } = {
		{ "Engine", { span("apksim " .. (st.version or "") .. "  ·  " .. word, tone) } },
		{
			"Runtime",
			if st.runtime
				then { span(st.runtime.label .. (if st.runtime.kind == "container" then " container" else " on PATH"), "muted") }
				else { span("apksim is not installed and no Docker or Podman was found", "warning") },
		},
	}
	if st.port then
		local address: { Spans } = { "Address", span("127.0.0.1:" .. tostring(st.port), "muted") }
		table.insert(items, address)
	end
	local children: { Node } = { ui.kv(items), N("row", { key = "ctl", gap = "sm", align = "center", wrap = true }, ends) }
	if st.error then
		table.insert(children, ui.code(st.error))
	end
	local tail = if st.status == "error" then apksim.log() else nil
	if tail then
		table.insert(children, ui.code(tail))
	end
	return ui.card("apksim", children, { key = "engine", icon = "box", tone = if st.status == "error" then "error" else nil })
end

local function apps_view(state: State): Node
	local st = store.apksim()
	local out: { Node } = {
		N("row", { key = "abar", justify = "between", align = "center", gap = "sm", wrap = true }, {
			text({
				span("APK apps", "strong"),
				span("   run in a plain JVM by apksim, no virtual device needed", "muted"),
			}, "about"),
			btn("Open catalog", "apksim:catalog", { key = "catalog", icon = "dock-right", size = "sm" }),
			btn("In browser", "apksim:browser", {
				key = "browser",
				icon = "link",
				size = "sm",
				title = "The catalog in your own browser, where Upload APK… opens a file picker",
			}),
		}),
		apksim_card(state),
	}
	if #st.apps == 0 then
		table.insert(out, N("empty", {
			key = "atable",
			icon = "box",
			title = "No APKs in the catalog",
			text = "Add an .apk and apksim runs it in its own page, streaming the screen into Tern",
		}, { btn("Add APK…", "apksim:add", { key = "add", variant = "primary", icon = "plus" }) }))
		return N("col", { key = "apps", gap = "sm" }, out)
	end
	table.insert(out, N("table", {
		key = "atable",
		selectable = true,
		selected = state.app_sel,
		empty = "No APK matches",
		cols = {
			{ id = "name", head = "App", grow = 1, priority = 9 },
			{ id = "path", head = "Folder", priority = 3 },
			{ id = "act", head = "", align = "end", priority = 7 },
		} :: { any },
		rows = app_rows(state),
	}))
	if #store.apksim_flows() == 0 then
		table.insert(out, muted("Maestro flows (.yaml) in " .. util.tilde(store.apksim_flows_dir()) .. " show up as Run actions in each row's menu", "aflows"))
	end
	return N("col", { key = "apps", gap = "sm" }, out)
end

-- ---------------------------------------------------------------- setup view

local ACTION_LABEL: { [string]: string } = {
	["cmdline-tools"] = "Install",
	["platform-tools"] = "Install",
	emulator = "Install",
	bridge = "Retry",
	sdk = "Change…",
}

local function setup_rows(rows: { SetupRow }): { any }
	local out: { any } = {}
	for _, r in rows do
		local job = if r.action then store.job_for("setup:" .. r.action) else nil
		local act: any = ""
		if job then
			act = { meter = { value = job.progress or 0, title = job.sub or job.title } }
		elseif r.action and (not r.ok or r.action == "sdk") then
			act = {
				button = {
					text = ACTION_LABEL[r.action] or "Fix",
					act = "setup:" .. r.action,
					variant = if r.ok then "default" else "primary",
				},
			}
		end
		table.insert(out, {
			id = r.id,
			cells = {
				item = { text = r.label, dot = if r.ok then "success" else "warning" },
				detail = { span(r.detail, if r.ok then "muted" else "warning") },
				act = act,
			},
		})
	end
	return out
end

local function setup_table(key: string, rows: { any }): Node
	return N("table", {
		key = key,
		cols = {
			{ id = "item", head = "Item", priority = 9 },
			{ id = "detail", head = "Details", grow = 1, truncate = "middle", priority = 7 },
			{ id = "act", head = "", align = "end", priority = 8 },
		} :: { any },
		rows = rows,
	})
end

local function bridge_row(): SetupRow
	local status = bridge.status()
	local detail: string
	if status == "ready" then
		detail = "Running · " .. (bridge.base() or "")
	elseif status == "building" then
		detail = "Building (about 1–3 minutes the first time)…"
	elseif status == "starting" then
		detail = "Starting…"
	elseif status == "error" then
		detail = bridge.error() or "Something went wrong"
	else
		detail = if bridge.binary() then "Ready; it starts on its own once a device runs" else "Builds on its own the first time a screen is shown (needs a Rust toolchain)"
	end
	return {
		id = "bridge",
		label = "Screen component tern-avdpad-bridge",
		ok = status ~= "error",
		detail = detail,
		action = if status == "error" or (status == "off" and bridge.binary() == nil) then "bridge" else nil,
	}
end

local function prefs(): Node
	local s = store.settings()
	local sdk = store.sdk()
	return N("col", { key = "prefs", gap = "sm" }, {
		N("field", { key = "avd_home", label = "AVD home folder", variant = "row" }, {
			N("row", { key = "ctl", gap = "sm", align = "center" }, {
				text({ ui.path(if s.avd_home then util.tilde(s.avd_home) else sdk.avd_home) }, "path"),
				btn("Change…", "prompt:avd_home", { key = "change", size = "sm" }),
			}),
		}),
		N("switch", {
			key = "window",
			label = "Open the emulator's own window too",
			hint = "The emulator's own window stays hidden by default; the screen shows inside Tern",
			on = s.window,
		}),
		N("switch", {
			key = "slim",
			label = "Start through avdslim (Slim mode)",
			hint = "Starts headless, caps memory and trims system services; needs avdslim on PATH",
			on = s.slim,
		}),
		N("field", { key = "shots", label = "Screenshot folder", variant = "row" }, {
			N("row", { key = "ctl", gap = "sm", align = "center" }, {
				text({ ui.path(s.shot_dir) }, "path"),
				btn("Change…", "prompt:shots", { key = "change", size = "sm" }),
			}),
		}),
	})
end

local function setup_view(_state: State): Node
	local sdk = store.sdk()
	local rows = android.setup(sdk)
	local children: { Node } = {
		text({ span("Android", "strong"), span("   SDK, command-line tools and emulator", "muted") }, "ahead"),
		setup_table("atable", setup_rows(rows)),
	}
	table.insert(children, text({ span("Screen", "strong"), span("   Live device screens inside Tern", "muted") }, "bhead"))
	table.insert(children, setup_table("btable", setup_rows({ bridge_row() })))
	table.insert(children, text({ span("Preferences", "strong") }, "phead"))
	table.insert(children, prefs())
	return N("col", { key = "setup", gap = "sm" }, children)
end

-- ---------------------------------------------------------------- dock

local function confirm_strip(c: Confirm): Node
	local head_text: string
	local sentence: string
	local action: string
	if c.what == "delete" then
		head_text = "Delete " .. c.name .. "?"
		sentence = "The device and all its data and snapshots are deleted for good."
		action = "Delete"
	elseif c.what == "wipe" then
		head_text = "Factory reset " .. c.name .. "?"
		sentence = "Apps, data and settings installed in the device are cleared."
		action = "Wipe"
	else
		head_text = "Delete the system image " .. c.name .. "?"
		sentence = "Devices using it can no longer start; download it again when needed."
		action = "Delete"
	end
	return ui.card(head_text, {
		N("row", { key = "end", gap = "sm" }, {
			btn("Cancel", "confirm_cancel", { key = "cancel", variant = "quiet", keys = { "esc" } }),
			btn(action, "confirm_go", { key = "go", variant = "danger", keys = { "enter" } }),
		}),
		muted(sentence, "what"),
	}, { key = "confirm", tone = "error", icon = "trash", ["end"] = "dock.confirm.end" })
end

local function job_row(j: store.Job): Node
	local label: { Span } = { span(j.title) }
	if j.status == "failed" then
		label = { span(j.title, "error"), span("  " .. (j.error or "Failed"), "muted") }
	elseif j.status == "done" then
		label = { span(j.title), span("  Done", "success") }
	elseif j.status == "cancelled" then
		label = { span(j.title), span("  Cancelled", "muted") }
	elseif j.sub then
		table.insert(label, span("  " .. j.sub, "muted"))
	end
	local parts: { Node } = {}
	if j.status == "running" then
		local bar = ui.progress(j.progress, label)
		;(bar.p :: any).key = "bar"
		;(bar.p :: any).grow = 1
		table.insert(parts, bar)
		if j.cancel then
			table.insert(parts, btn("Cancel", "job_cancel=" .. tostring(j.id), { key = "x", size = "sm", variant = "quiet" }))
		end
	else
		local t = text(label, "label")
		;(t.p :: any).grow = 1
		table.insert(parts, N("icon", {
			key = "ic",
			name = if j.status == "failed" then "x-circle" elseif j.status == "done" then "check" else "slash",
			tone = if j.status == "failed" then "error" elseif j.status == "done" then "success" else "muted",
		}))
		table.insert(parts, t)
		table.insert(parts, btn("", "job_dismiss=" .. tostring(j.id), { key = "x", size = "sm", variant = "quiet", icon = "x", title = "Close" }))
	end
	return N("row", { key = "job" .. tostring(j.id), gap = "sm", align = "center" }, parts)
end

local LEGEND: { [string]: { { any } } } = {
	-- r and n show on the head's buttons.
	devices = {
		{ { "enter" }, "Start / open the screen" },
		{ { "s" }, "Stop" },
		{ { "tab" }, "Switch view" },
	},
	images = {
		{ { "up", "down" }, "Select" },
		{ { "enter" }, "Download" },
		{ { "r" }, "Refresh the list" },
		{ { "tab" }, "Switch view" },
	},
	apps = {
		{ { "up", "down" }, "Select" },
		{ { "enter" }, "Open the app" },
		{ { "a" }, "Add an APK" },
		{ { "tab" }, "Switch view" },
	},
	setup = {
		{ { "r" }, "Check again" },
		{ { "tab" }, "Switch view" },
	},
}

local function legend(state: State): Node
	local spans: { Span } = {}
	for _, entry in LEGEND[state.view] do
		for _, k in entry[1] do
			table.insert(spans, span(k, "key"))
		end
		table.insert(spans, span(" " .. entry[2] .. "   ", "muted"))
	end
	return text(spans, "legend")
end

local function dock(state: State): Node
	local children: { Node } = {}
	if state.confirm then
		table.insert(children, confirm_strip(state.confirm))
	end
	local jobs: { Node } = {}
	for _, j in store.jobs() do
		table.insert(jobs, job_row(j))
	end
	if #jobs > 0 then
		table.insert(children, N("col", { key = "jobs", gap = "xs" }, jobs))
	end
	table.insert(children, legend(state))
	return N("col", { gap = "sm" }, children)
end

-- ---------------------------------------------------------------- sheets

local FAMILY_LABEL: { [string]: string } = {
	phone = "Phone",
	tablet = "Tablet",
	foldable = "Foldable",
	wear = "Wearable",
	tv = "TV",
	auto = "Auto",
	desktop = "Desktop",
}

local RAM_OPTIONS = {
	{ value = "0", label = "Default" },
	{ value = "2048", label = "2 GB" },
	{ value = "3072", label = "3 GB" },
	{ value = "4096", label = "4 GB" },
	{ value = "6144", label = "6 GB" },
	{ value = "8192", label = "8 GB" },
}

local STORAGE_OPTIONS = {
	{ value = "0", label = "Default" },
	{ value = "8", label = "8 GB" },
	{ value = "16", label = "16 GB" },
	{ value = "32", label = "32 GB" },
	{ value = "64", label = "64 GB" },
}

local function find_profile(id: string?): types.Profile?
	for _, p in all_profiles() do
		if p.id == id then
			return p
		end
	end
	return nil
end

local function find_image(id: string?): types.Image?
	for _, img in all_images() do
		if img.id == id then
			return img
		end
	end
	return nil
end

-- Images that suit a profile: the same family (phones, tablets and foldables share phone images).
local function images_for(profile: types.Profile?): { types.Image }
	local fam = if profile then profile.family else "phone"
	if fam == "tablet" or fam == "foldable" then
		fam = "phone"
	end
	local out: { types.Image } = {}
	for _, img in all_images() do
		if img.family == fam then
			table.insert(out, img)
		end
	end
	return out
end

local function pick_image(profile: types.Profile?, current: string?): string?
	local list = images_for(profile)
	for _, img in list do
		if img.id == current then
			return current
		end
	end
	for _, img in list do
		if img.recommended then
			return img.id
		end
	end
	for _, img in list do
		if img.installed then
			return img.id
		end
	end
	return if #list > 0 then list[1].id else nil
end

local function pick_profile(current: string?): string?
	local list = all_profiles()
	for _, p in list do
		if p.id == current then
			return current
		end
	end
	for _, p in list do
		if p.featured and p.family == "phone" then
			return p.id
		end
	end
	return if #list > 0 then list[1].id else nil
end

-- "Pixel 8 API 35" → "Pixel_8_API_35".
local function avd_id(display: string): string
	local s = string.gsub(util.trim(display), "[^%w%._%-]+", "_")
	s = string.gsub(s, "_+", "_")
	s = string.gsub(s, "^_+", "")
	s = string.gsub(s, "_+$", "")
	return if s == "" then "Device" else s
end

-- Keeps an untouched name in step with the chosen profile and image.
local function derive_android_name(sh: AndroidSheet)
	if sh.touched then
		return
	end
	local p = find_profile(sh.profile)
	local img = find_image(sh.image)
	local base = if p then p.name else "Android"
	if img then
		base ..= " API " .. img.api_str
	end
	-- Unique among existing AVD names.
	local taken: { [string]: boolean } = {}
	for _, d in store.devices() do
		taken[avd_name(d)] = true
	end
	local name = base
	local n = 2
	while taken[avd_id(name)] do
		name = base .. " (" .. tostring(n) .. ")"
		n += 1
	end
	sh.name = new_field(name)
end

local function sync_android_sheet(sh: AndroidSheet)
	sh.profile = pick_profile(sh.profile)
	sh.image = pick_image(find_profile(sh.profile), sh.image)
	derive_android_name(sh)
end

local function open_sheet(state: State)
	state.prompt = nil
	state.picker = nil
	state.confirm = nil
	store.load_profiles()
	store.load_images(false)
	local sh: AndroidSheet = {
		kind = "android",
		profile = nil,
		image = nil,
		ram = "0",
		storage = "0",
		name = new_field(""),
		touched = false,
		error = nil,
	}
	sync_android_sheet(sh)
	state.sheet = sh
	frame_focus(state.cx, SHEET_NAME_ID)
end

local function close_sheet(state: State)
	state.sheet = nil
	frame_focus(state.cx, nil)
end

local function sheet_foot(label: string, disabled: (string | boolean)?, icon: string?): Node
	return N("row", { key = "foot", justify = "end", gap = "sm" }, {
		btn("Cancel", "sheet_cancel", { key = "cancel", variant = "quiet", keys = { "esc" } }),
		btn(label, "sheet_submit", {
			key = "submit",
			variant = "primary",
			keys = { "enter" },
			icon = icon or "plus",
			disabled = disabled or false,
		}),
	})
end

local function android_sheet_check(sh: AndroidSheet): string?
	local sdk = store.sdk()
	if sdk.root == nil then
		return "No Android SDK found"
	elseif sdk.avdmanager == nil then
		return "Install the Android command-line tools first"
	elseif sh.profile == nil then
		return "Choose a device model"
	elseif sh.image == nil then
		return "Choose a system image"
	end
	return android.validate_name(sdk, avd_id(sh.name.text))
end

local function android_sheet(sh: AndroidSheet): Node
	local sdk = store.sdk()
	local children: { Node } = {}
	local _, perr, ploading = store.profiles()
	local _, ierr, iloading = store.images()
	if sdk.root == nil then
		table.insert(children, N("empty", {
			key = "nosdk",
			icon = "mi-android",
			title = "No Android SDK found",
			text = "Install Android Studio, or install the official command-line tools from the Setup tab, then create a device",
		}, { btn("Go to Setup", "goto_setup", { key = "go", variant = "primary" }) }))
		table.insert(children, sheet_foot("Create", "No Android SDK found"))
		return N("overlay", {
			key = "sheet",
			icon = "mi-android",
			head = "New Android virtual device",
			modal = true,
			size = "lg",
			["end"] = "layer.sheet.end",
			foot = "layer.sheet.foot",
		}, children)
	end
	if sdk.avdmanager == nil then
		table.insert(children, N("empty", {
			key = "notools",
			variant = "inline",
			icon = "wrench",
			title = "Command-line tools required",
			text = "Creating devices and downloading system images use the official avdmanager and sdkmanager",
		}, {
			btn("Install command-line tools", "setup:cmdline-tools", {
				key = "fix",
				icon = "download",
				busy = store.job_for("setup:cmdline-tools") ~= nil,
			}),
		}))
	end
	-- Device profile.
	local popts: { any } = {}
	local featured: { any } = {}
	for _, p in all_profiles() do
		local detail: string? = nil
		if p.screen then
			detail = (if p.screen.inches then string.format("%.1f″ · ", p.screen.inches) else "")
				.. tostring(p.screen.w)
				.. "×"
				.. tostring(p.screen.h)
		end
		local opt = { value = p.id, label = p.name, detail = detail, group = FAMILY_LABEL[p.family] or p.family }
		if p.featured then
			table.insert(featured, { value = p.id, label = p.name, detail = detail, group = "Common" })
		else
			table.insert(popts, opt)
		end
	end
	for i = #featured, 1, -1 do
		table.insert(popts, 1, featured[i])
	end
	local prof = find_profile(sh.profile)
	local phint: string? = perr
	if prof and prof.screen then
		phint = (prof.oem ~= "" and prof.oem .. " · " or "") .. (screen_text({ w = prof.screen.w, h = prof.screen.h, dpi = prof.screen.dpi }) or "")
	end
	table.insert(children, N("field", { key = "profile", label = "Device model", hint = phint }, {
		N("select", {
			key = "select",
			value = sh.profile,
			options = popts,
			placeholder = if ploading then "Reading device models…" else "Choose a device model",
			disabled = if ploading and #popts == 0 then "Reading" else false,
		}),
	}))
	-- System image.
	local iopts: { any } = {}
	local avail: { any } = {}
	for _, img in images_for(prof) do
		local label = img.version .. " · " .. img.tag_display
		if img.installed then
			table.insert(iopts, {
				value = img.id,
				label = label,
				detail = "API " .. img.api_str .. (if img.recommended then " · Recommended" else ""),
				group = "Downloaded",
			})
		else
			table.insert(avail, {
				value = img.id,
				label = label,
				detail = (if img.recommended then "Recommended · " else "") .. (if img.size then util.size(img.size) else "API " .. img.api_str),
				group = "Available",
			})
		end
	end
	for _, o in avail do
		table.insert(iopts, o)
	end
	local img = find_image(sh.image)
	local ihint: string? = nil
	if img then
		ihint = if img.installed then "Downloaded · " .. img.abi else "Needs a download" .. (if img.size then " · " .. util.size(img.size) else "") .. " · " .. img.abi
	elseif ierr then
		ihint = ierr
	end
	table.insert(children, N("field", { key = "image", label = "System image", hint = ihint }, {
		N("select", {
			key = "select",
			value = sh.image,
			options = iopts,
			placeholder = if iloading then "Fetching the image list…" else "Choose a system image",
			empty = if iloading then "Fetching the image list…" else "No image suits this model",
		}),
	}))
	-- Name.
	local id = avd_id(sh.name.text)
	local err = sh.error or android.validate_name(sdk, id)
	table.insert(children, N("field", {
		key = "name",
		label = "Name",
		hint = "AVD name: " .. id,
		error = if sh.name.text ~= "" then err else nil,
	}, {
		N("input", { key = "input", text = sh.name.text, cursor = field.utf16_cursor(sh.name), placeholder = "Device name", variant = "field" }),
	}))
	-- Hardware.
	table.insert(children, N("row", { key = "hw", gap = "md" }, {
		N("field", { key = "ram", label = "RAM", grow = 1, basis = 0 }, {
			N("select", { key = "select", value = sh.ram, options = RAM_OPTIONS }),
		}),
		N("field", { key = "storage", label = "Internal storage", grow = 1, basis = 0 }, {
			N("select", { key = "select", value = sh.storage, options = STORAGE_OPTIONS }),
		}),
	}))
	local needs_download = img ~= nil and not img.installed
	if needs_download then
		table.insert(children, text({
			span("Downloading a system image accepts the ", "muted"),
			ui.link("Android SDK license terms", "https://developer.android.com/studio/terms"),
			span(". The download runs in the background and the device is created once it finishes.", "muted"),
		}, "license"))
	end
	local check = android_sheet_check(sh)
	table.insert(children, sheet_foot(if needs_download then "Download and create" else "Create", check or false, if needs_download then "download" else "plus"))
	return N("overlay", {
		key = "sheet",
		icon = "mi-android",
		head = "New Android virtual device",
		meta = "Shared with Android Studio",
		modal = true,
		size = "lg",
		["end"] = "layer.sheet.end",
		foot = "layer.sheet.foot",
	}, children)
end

local PROMPTS: { [string]: { head: string, label: string, hint: string, placeholder: string, submit: string, icon: string } } = {
	rename = { head = "Rename", label = "New name", hint = "Changes the display name only", placeholder = "Name", submit = "Rename", icon = "pen" },
	url = { head = "Open a link on the device", label = "Link", hint = "A web address or an app's deep link", placeholder = "https://example.com", submit = "Open", icon = "link" },
	sdk = {
		head = "Android SDK location",
		label = "Folder",
		hint = "Left empty, it is detected automatically (ANDROID_HOME, Android Studio's settings, the default location)",
		placeholder = "~/Library/Android/sdk",
		submit = "Save",
		icon = "folder",
	},
	avd_home = {
		head = "AVD home folder",
		label = "Folder",
		hint = "Left empty, it is detected automatically (ANDROID_AVD_HOME, ANDROID_USER_HOME, the default location)",
		placeholder = "~/.android/avd",
		submit = "Save",
		icon = "folder",
	},
	shots = { head = "Screenshot folder", label = "Folder", hint = "Device screenshots are saved here as PNG", placeholder = "~/Desktop", submit = "Save", icon = "folder" },
}

local function open_prompt(
	state: State,
	what: "rename" | "url" | "sdk" | "avd_home" | "shots",
	target: string?,
	initial: string
)
	state.sheet = nil
	state.picker = nil
	state.confirm = nil
	state.prompt = { what = what, target = target, input = new_field(initial), error = nil }
	frame_focus(state.cx, PROMPT_ID)
end

local function close_prompt(state: State)
	state.prompt = nil
	frame_focus(state.cx, nil)
end

local function prompt_view(p: Prompt): Node
	local spec = PROMPTS[p.what]
	local d = store.device(p.target)
	return N("overlay", {
		key = "prompt",
		icon = spec.icon,
		head = spec.head,
		meta = if d then d.name else nil,
		modal = true,
		size = "md",
		foot = "layer.prompt.foot",
		actions = { outside = "prompt_cancel" },
	}, {
		N("field", { key = "value", label = spec.label, hint = spec.hint, error = p.error }, {
			N("input", {
				key = "input",
				text = p.input.text,
				cursor = field.utf16_cursor(p.input),
				placeholder = spec.placeholder,
				variant = "field",
			}),
		}),
		N("row", { key = "foot", justify = "end", gap = "sm" }, {
			btn("Cancel", "prompt_cancel", { key = "cancel", variant = "quiet", keys = { "esc" } }),
			btn(spec.submit, "prompt_submit", { key = "submit", variant = "primary", keys = { "enter" } }),
		}),
	})
end

-- ---------------------------------------------------------------- apk picker

local PICKER_TABLE = "layer.picker.atable"
local APK_DIR_KEY = "apk_dir"

-- A directory that exists lists without error; a file raises. There is no stat in `tern.fs`.
local function is_dir(path: string): boolean
	if not util.exists(path) then
		return false
	end
	local ok = pcall(tern.fs.list, path)
	return ok
end

-- The folder the picker was last in, when it still exists.
local function remembered_apk_dir(): string?
	local ok, dir = pcall(tern.kv.get, APK_DIR_KEY)
	if ok and type(dir) == "string" and is_dir(dir) then
		return dir
	end
	return nil
end

local function remember_apk_dir(dir: string)
	pcall(tern.kv.set, APK_DIR_KEY, dir)
end

local function picker_count(p: Picker): number
	return #p.dirs + #p.files
end

-- Row `i`, folders first.
local function picker_name(p: Picker, i: number): string?
	if i <= #p.dirs then
		return p.dirs[i]
	elseif i <= picker_count(p) then
		return p.files[i - #p.dirs]
	end
	return nil
end

-- Reads `p.dir`: its folders and .apk files, with the first file selected when there is one.
local function picker_scan(p: Picker)
	p.dirs = {}
	p.files = {}
	for _, name in util.list(p.dir) do
		local path = util.join(p.dir, name)
		if is_dir(path) then
			table.insert(p.dirs, name)
		elseif util.ends(string.lower(name), ".apk") then
			table.insert(p.files, name)
		end
	end
	table.sort(p.dirs)
	table.sort(p.files)
	p.sel = if #p.files > 0 then #p.dirs + 1 elseif #p.dirs > 0 then 1 else 0
end

local function picker_go(p: Picker, dir: string)
	p.dir = dir
	p.error = nil
	picker_scan(p)
	remember_apk_dir(dir)
end

-- Up from `dir`, stopping at the root.
local function picker_up(p: Picker)
	local parent = util.dirname(p.dir)
	if p.dir ~= "/" and parent ~= p.dir then
		picker_go(p, parent)
	end
end

local function picker_close(state: State)
	state.picker = nil
end

-- Starts at the last-used folder, else where the focused pane is, else at home. A `path` (an
-- .apk that was dropped on the block) starts in its folder with that file selected.
local function open_picker(state: State, what: "install" | "apksim", target: string?, path: string?)
	local start = remembered_apk_dir()
	local drop = if path and util.ends(string.lower(path), ".apk") and util.exists(path) then path else nil
	if drop then
		start = util.dirname(drop)
	end
	if start == nil then
		local cwd = state.cx.cwd
		if cwd and string.match(cwd, "^/") and is_dir(cwd) then
			start = cwd
		end
	end
	local dir: string = start or util.home()
	state.sheet = nil
	state.prompt = nil
	state.confirm = nil
	local p: Picker = { what = what, target = target, dir = dir, dirs = {}, files = {}, sel = 0, error = nil }
	picker_scan(p)
	if drop then
		local name = util.basename(drop)
		for i = 1, picker_count(p) do
			if picker_name(p, i) == name then
				p.sel = i
			end
		end
	end
	state.picker = p
end

-- An .apk dropped on the block opens the catalog picker on that file, as if browsed to in it.
local function open_dropped_apk(state: State, path: string)
	state.view = "apps"
	open_picker(state, "apksim", nil, path)
end

local function picker_choose(state: State, p: Picker, name: string)
	local path = util.join(p.dir, name)
	if is_dir(path) then
		picker_go(p, path)
		return
	end
	remember_apk_dir(p.dir)
	if p.what == "install" then
		store.install(state.cx, p.target or "", path)
		picker_close(state)
		return
	end
	local added, why = store.apksim_add(state.cx, path)
	if not added then
		p.error = why or "Could not add the APK"
		return
	end
	picker_close(state)
end

local function picker_enter(state: State, i: number)
	local p = state.picker
	if p == nil then
		return
	end
	local name = picker_name(p, i)
	if name then
		picker_choose(state, p, name)
	end
end

local function picker_view(state: State, p: Picker): Node
	local rows: { any } = {}
	for _, name in p.dirs do
		table.insert(rows, { id = name, cells = { name = { text = name .. "/", icon = "folder", tone = "muted" } } })
	end
	for _, name in p.files do
		table.insert(rows, { id = name, cells = { name = { text = name, icon = "box" } } })
	end
	local children: { Node } = {
		N("row", { key = "bar", align = "center", gap = "sm" }, {
			btn("Up", "picker:up", { key = "up", size = "sm", icon = "arrow-up", disabled = p.dir == "/" }),
			text({ span(util.tilde(p.dir), "muted") }, "where"),
		}),
	}
	if #rows == 0 then
		table.insert(children, N("empty", {
			key = "none",
			variant = "inline",
			icon = "box",
			title = "No APKs in this folder",
			text = "Open a folder that has an .apk in it",
		}))
	else
		table.insert(children, N("table", {
			key = "atable",
			selectable = true,
			selected = picker_name(p, p.sel),
			cols = { { id = "name", head = "File", grow = 1 } } :: { any },
			rows = rows,
		}))
	end
	if p.error then
		table.insert(children, text({ span(p.error, "error") }, "error"))
	end
	table.insert(children, N("row", { key = "foot", justify = "end", gap = "sm" }, {
		btn("Cancel", "picker:cancel", { key = "cancel", variant = "quiet", keys = { "esc" } }),
	}))
	local d = store.device(p.target)
	return N("overlay", {
		key = "picker",
		icon = if p.what == "install" then "download" else "box",
		head = if p.what == "install" then "Install an APK" else "Add an APK to apksim",
		meta = if d then d.name else nil,
		modal = true,
		size = "md",
		foot = "layer.picker.foot",
		actions = { outside = "picker:cancel" },
	}, children)
end

local function layer(state: State): Node?
	local sh = state.sheet
	if sh then
		sync_android_sheet(sh)
		return N("col", {}, { android_sheet(sh) })
	end
	if state.prompt then
		return N("col", {}, { prompt_view(state.prompt) })
	end
	if state.picker then
		return N("col", {}, { picker_view(state, state.picker) })
	end
	return nil
end

-- ---------------------------------------------------------------- actions

local function submit_sheet(state: State)
	local sh = state.sheet
	if sh == nil then
		return
	end
	local cx = state.cx
	local check = android_sheet_check(sh)
	if check then
		sh.error = check
		return
	end
	local img = find_image(sh.image)
	if img == nil then
		return
	end
	local spec: types.AvdSpec = {
		name = avd_id(sh.name.text),
		display = util.trim(sh.name.text),
		image = img.id,
		device = sh.profile or "",
		ram_mb = if sh.ram ~= "0" then tonumber(sh.ram) else nil,
		storage_gb = if sh.storage ~= "0" then tonumber(sh.storage) else nil,
	}
	close_sheet(state)
	store.create_android(cx, spec, img, function(id)
		if id then
			state.selected = id
			state.view = "devices"
			cx:render()
		end
	end)
end

local function submit_prompt(state: State)
	local p = state.prompt
	if p == nil then
		return
	end
	local value = util.trim(p.input.text)
	local cx = state.cx
	if p.what == "rename" then
		if value == "" then
			p.error = "The name cannot be empty"
			return
		end
		store.rename(cx, p.target or "", value)
	elseif p.what == "url" then
		if value == "" then
			p.error = "Enter a link"
			return
		end
		store.open_url(cx, p.target or "", value)
	elseif p.what == "sdk" then
		if value ~= "" and not util.exists(util.expand(value)) then
			p.error = "The folder does not exist"
			return
		end
		store.set_setting("sdk_root", if value == "" then nil else util.expand(value))
	elseif p.what == "avd_home" then
		if value ~= "" and not util.exists(util.expand(value)) then
			p.error = "The folder does not exist"
			return
		end
		store.set_setting("avd_home", if value == "" then nil else util.expand(value))
	elseif p.what == "shots" then
		if value == "" then
			p.error = "Enter a folder"
			return
		end
		store.set_setting("shot_dir", util.expand(value))
	end
	close_prompt(state)
end

local function ask_confirm(state: State, what: "delete" | "wipe" | "delete_image", target: string, name: string)
	state.confirm = { what = what, target = target, name = name }
end

local function run_confirm(state: State)
	local c = state.confirm
	if c == nil then
		return
	end
	state.confirm = nil
	if c.what == "delete" then
		store.delete(state.cx, c.target)
	elseif c.what == "wipe" then
		store.wipe(state.cx, c.target)
	else
		local img = find_image(c.target)
		if img then
			store.delete_image(state.cx, img)
		end
	end
end

local function open_beside(state: State, d: types.Device)
	local url = bridge.url(d.id)
	if url == nil then
		local status = bridge.status()
		if status == "error" then
			state.cx:toast("error", "The screen component is unavailable", bridge.error())
		else
			state.cx:toast("info", "The screen is not ready yet", if status == "building" then "The screen component is building (about 1–3 minutes)" else "Try again in a moment")
		end
		return
	end
	state.cx:open(url)
end

-- The selected device's main action: start it, or show its screen.
local function primary_action(state: State)
	local d = selected(state)
	if d == nil then
		return
	end
	if d.state == "off" and d.available then
		store.start(state.cx, d.id, nil)
	elseif d.state == "on" then
		open_beside(state, d)
	end
end

local function fix_image(state: State, d: types.Device)
	local cfg = android.config(store.sdk(), avd_name(d))
	local sysdir = if cfg then cfg["image.sysdir.1"] else nil
	if sysdir == nil then
		state.cx:toast("error", "Cannot read this device's system image")
		return
	end
	local pkg = string.gsub(string.gsub(sysdir, "/+$", ""), "/", ";")
	local api_str = string.match(pkg, "android%-([^;]+)") or "?"
	local img: types.Image = {
		id = pkg,
		api = tonumber(string.match(api_str, "^%d+") or "") or 0,
		api_str = api_str,
		tag = string.match(pkg, "^[^;]+;[^;]+;([^;]+)") or "",
		tag_display = d.tag or "",
		abi = d.abi or "",
		version = d.os,
		installed = false,
		family = d.family,
	}
	store.download_image(state.cx, img, function(ok)
		if ok then
			store.refresh()
		end
	end)
end

-- One device action by name (buttons, row menus, the more menu and keys share these).
local function device_action(state: State, act: string, id: string?)
	local d = if id then store.device(id) else selected(state)
	if d == nil then
		return
	end
	local cx = state.cx
	if act == "start" or act == "Start" then
		store.start(cx, d.id, nil)
	elseif act == "cold" or act == "Cold boot" then
		store.start(cx, d.id, { cold = true })
	elseif act == "start_window" then
		store.start(cx, d.id, { window = true })
	elseif act == "start_wipe" then
		store.start(cx, d.id, { wipe = true, cold = true })
	elseif act == "stop" or act == "Stop" then
		store.stop(cx, d.id)
	elseif act == "beside" or act == "Open beside" then
		open_beside(state, d)
	elseif act == "shot" or act == "Screenshot" then
		store.screenshot(cx, d.id)
	elseif act == "install" then
		if d.state == "on" then
			open_picker(state, "install", d.id)
		end
	elseif act == "url" then
		if d.state == "on" then
			open_prompt(state, "url", d.id, "")
		end
	elseif act == "rename" or act == "Rename" then
		open_prompt(state, "rename", d.id, d.name)
	elseif act == "wipe" or act == "Wipe data" then
		if d.state == "off" then
			ask_confirm(state, "wipe", d.id, d.name)
		end
	elseif act == "delete" or act == "Delete" then
		if d.state == "off" then
			ask_confirm(state, "delete", d.id, d.name)
		else
			cx:toast("info", "Stop " .. d.name .. " before deleting it")
		end
	elseif act == "dark" then
		store.set_dark(cx, d.id, true)
	elseif act == "light" then
		store.set_dark(cx, d.id, false)
	elseif act == "copy_path" then
		if d.path then
			cx:copy(d.path)
			cx:toast("success", "Copied the path", util.tilde(d.path))
		end
	elseif act == "fix_image" then
		fix_image(state, d)
	end
end

local function new_device(state: State)
	open_sheet(state)
end

-- An APK for the apksim catalog: picked here, then the store copies it in when it is valid.
local function add_app(state: State)
	open_picker(state, "apksim", nil)
end

local function move_app(state: State, step: number)
	local apps = store.apksim().apps
	if #apps == 0 then
		return
	end
	local at = 0
	for i, app in apps do
		if app.path == state.app_sel then
			at = i
		end
	end
	state.app_sel = apps[math.clamp(if at == 0 then 1 else at + step, 1, #apps)].path
end

-- Shows an APK's screen in a browser block: apksim starts when it is off.
local function open_app(state: State, path: string?)
	if path == nil then
		return
	end
	for _, app in store.apksim().apps do
		if app.path == path and app.id then
			store.apksim_open(state.cx, app.id)
			return
		end
	end
	state.cx:toast("info", "That app is not served yet", "Start apksim to give it an id")
end

local function apksim_action(state: State, action: string)
	local cx = state.cx
	if action == "start" then
		store.apksim_start(cx)
	elseif action == "stop" then
		store.apksim_stop(cx)
	elseif action == "restart" then
		store.apksim_restart(cx)
	elseif action == "catalog" then
		store.apksim_open(cx, nil)
	elseif action == "browser" then
		store.apksim_external(cx)
	elseif action == "open" then
		open_app(state, state.app_sel)
	elseif action == "add" then
		add_app(state)
	end
end

local function setup_action(state: State, action: string)
	if action == "sdk" then
		open_prompt(state, "sdk", nil, store.settings().sdk_root or "")
	elseif action == "avd_home" then
		open_prompt(state, "avd_home", nil, store.settings().avd_home or "")
	elseif action == "shots" then
		open_prompt(state, "shots", nil, util.tilde(store.settings().shot_dir))
	else
		store.setup_action(state.cx, action)
	end
end

-- ---------------------------------------------------------------- events

local function ends(id: string?, suffix: string): boolean
	return id ~= nil and util.ends(id, suffix)
end

local function on_event(state: State, ev: UiEvent)
	local cx = state.cx
	local act = ev.act
	-- The picker: rows and its one button.
	local pick = state.picker
	if pick then
		if ev.id == PICKER_TABLE and type(ev.item) == "string" then
			if ev.ev == "select" then
				for i = 1, picker_count(pick) do
					if picker_name(pick, i) == ev.item then
						pick.sel = i
					end
				end
				return
			elseif ev.ev == "activate" then
				picker_choose(state, pick, ev.item)
				return
			end
		end
		if ev.ev == "action" and act == "picker:up" then
			picker_up(pick)
			return
		elseif ev.ev == "action" and act == "picker:cancel" then
			picker_close(state)
			return
		end
	end
	-- Sheets first: their selects and inputs.
	local sh = state.sheet
	if sh and ev.id and util.starts(ev.id, "layer.sheet") then
		if ev.ev == "change" and type(ev.value) == "string" then
			if ends(ev.id, ".profile.select") then
				sh.profile = ev.value
			elseif ends(ev.id, ".image.select") then
				sh.image = ev.value
			elseif ends(ev.id, ".ram.select") then
				sh.ram = ev.value
			elseif ends(ev.id, ".storage.select") then
				sh.storage = ev.value
			end
			sh.error = nil
			sync_android_sheet(sh)
			return
		end
		if ev.ev == "edit" and ev.id == SHEET_NAME_ID then
			if field.edit(sh.name, ev) then
				local s: any = sh
				s.touched = true
				s.error = nil
			end
			return
		end
		if ev.ev == "focus" then
			frame_focus(cx, SHEET_NAME_ID)
			return
		end
	end
	if state.prompt and ev.ev == "edit" and ev.id == PROMPT_ID then
		if field.edit(state.prompt.input, ev) then
			state.prompt.error = nil
		end
		return
	end
	if state.prompt and ev.ev == "focus" then
		frame_focus(cx, PROMPT_ID)
		return
	end
	if ev.ev == "select" then
		if ev.id == "main.nav" and (ev.item == "devices" or ev.item == "images" or ev.item == "apps" or ev.item == "setup") then
			state.view = ev.item
		elseif ends(ev.id, ".afilter") and type(ev.item) == "string" then
			state.image_filter = ev.item
		elseif ev.id == "main.devices.panes.table" and type(ev.item) == "string" then
			state.selected = ev.item
		elseif ev.id == "main.images.atable" and type(ev.item) == "string" then
			state.image_sel = ev.item
		elseif ev.id == "main.apps.atable" and type(ev.item) == "string" then
			state.app_sel = ev.item
		end
		return
	end
	if ev.ev == "activate" then
		if ev.id == "main.devices.panes.table" and type(ev.item) == "string" then
			state.selected = ev.item
			primary_action(state)
		elseif ev.id == "main.images.atable" and type(ev.item) == "string" then
			local img = find_image(ev.item)
			if img and not img.installed then
				store.download_image(cx, img, nil)
			end
		elseif ev.id == "main.apps.atable" and type(ev.item) == "string" then
			state.app_sel = ev.item
			open_app(state, ev.item)
		end
		return
	end
	if ev.ev == "change" then
		local on = if type(ev.checked) == "boolean" then ev.checked elseif type(ev.value) == "boolean" then ev.value else nil
		if on ~= nil and ends(ev.id, ".prefs.window") then
			store.set_setting("window", on)
		elseif on ~= nil and ends(ev.id, ".prefs.slim") then
			store.set_setting("slim", on)
		end
		return
	end
	if ev.ev ~= "action" or act == nil then
		return
	end
	-- Table row menus and button cells carry the row as `item`.
	if ev.id == "main.devices.panes.table" and type(ev.item) == "string" then
		state.selected = ev.item
		device_action(state, act, ev.item)
		return
	end
	if ev.id == "main.images.atable" and type(ev.item) == "string" then
		local img = find_image(ev.item)
		if img then
			if act == "download" or act == "Download" then
				store.download_image(cx, img, nil)
			elseif act == "delete_image" or act == "Delete image" then
				ask_confirm(state, "delete_image", img.id, img.version .. " · " .. img.tag_display)
			end
		end
		return
	end
	if ev.id == "main.apps.atable" and type(ev.item) == "string" then
		state.app_sel = ev.item
		if act == "apksim:open" or act == "Open" then
			open_app(state, ev.item)
		elseif act == "apksim:remove" or act == "Remove" then
			store.apksim_remove(cx, ev.item)
		elseif util.starts(act, "Run ") then
			local stem = string.sub(act, #"Run " + 1)
			for _, f in store.apksim_flows() do
				if string.gsub(util.basename(f), "%.ya?ml$", "") == stem then
					store.apksim_flow(cx, ev.item, f)
					break
				end
			end
		end
		return
	end
	if ends(ev.id, ".more") then
		device_action(state, act, nil)
		return
	end
	if util.starts(act, "setup:") then
		setup_action(state, string.sub(act, #"setup:" + 1))
		return
	end
	if util.starts(act, "prompt:") then
		setup_action(state, string.sub(act, #"prompt:" + 1))
		return
	end
	if util.starts(act, "apksim:") then
		apksim_action(state, string.sub(act, #"apksim:" + 1))
		return
	end
	if act == "job_cancel" and ev.value then
		store.cancel_job(tonumber(ev.value) or -1)
	elseif act == "job_dismiss" and ev.value then
		store.dismiss(tonumber(ev.value) or -1)
	elseif act == "refresh" then
		store.detect()
		store.refresh()
	elseif act == "new" then
		new_device(state)
	elseif act == "goto_setup" then
		close_sheet(state)
		state.view = "setup"
	elseif act == "reload_images" then
		store.load_images(true)
	elseif act == "sheet_cancel" then
		close_sheet(state)
	elseif act == "sheet_submit" then
		submit_sheet(state)
	elseif act == "prompt_cancel" then
		close_prompt(state)
	elseif act == "prompt_submit" then
		submit_prompt(state)
	elseif act == "confirm_cancel" then
		state.confirm = nil
	elseif act == "confirm_go" then
		run_confirm(state)
	elseif act == "noop" then
		return
	else
		device_action(state, act, nil)
	end
end

-- ---------------------------------------------------------------- keys

local function move_image(state: State, step: number)
	local list = shown_images(state)
	if #list == 0 then
		return
	end
	local at = 0
	for i, img in list do
		if img.id == state.image_sel then
			at = i
		end
	end
	state.image_sel = list[math.clamp(if at == 0 then 1 else at + step, 1, #list)].id
end

local function on_key(state: State, key: Key): boolean
	local cx = state.cx
	-- Open picker: arrows move, Enter opens a folder or chooses the APK, left goes up.
	local pick = state.picker
	if pick then
		local name = key.name
		if name == "escape" then
			picker_close(state)
		elseif name == "enter" then
			picker_enter(state, pick.sel)
		elseif name == "up" or name == "k" then
			if pick.sel > 1 then
				pick.sel -= 1
			end
		elseif name == "down" or name == "j" then
			if pick.sel < picker_count(pick) then
				pick.sel += 1
			end
		elseif name == "left" or name == "h" or name == "backspace" then
			picker_up(pick)
		else
			return false
		end
		return true
	end
	-- Open sheet: typing edits the name; Enter submits; Escape closes.
	local sh = state.sheet
	if sh then
		if key.name == "escape" then
			close_sheet(state)
		elseif key.name == "enter" then
			submit_sheet(state)
		elseif field.key(sh.name, key) then
			local s: any = sh
			s.touched = true
			s.error = nil
		else
			return false
		end
		return true
	end
	local p = state.prompt
	if p then
		if key.name == "escape" then
			close_prompt(state)
		elseif key.name == "enter" then
			submit_prompt(state)
		elseif field.key(p.input, key) then
			p.error = nil
		else
			return false
		end
		return true
	end
	if state.confirm then
		if key.name == "escape" then
			state.confirm = nil
		elseif key.name == "enter" then
			run_confirm(state)
		else
			return false
		end
		return true
	end
	-- A file dropped on the middle of the block arrives as a paste of its path; an .apk opens
	-- the picker the same way a drop on the block's edge does.
	if key.name == "paste" and type(key.text) == "string" then
		for _, line in util.lines(key.text) do
			local path = util.expand(util.trim(line))
			if util.ends(string.lower(path), ".apk") and util.exists(path) then
				open_dropped_apk(state, path)
				return true
			end
		end
	end
	if key.ctrl or key.meta or key.alt then
		return false
	end
	local name = key.name
	if name == "tab" or name == "[" or name == "]" then
		local step = if key.shift or name == "[" then -1 else 1
		local at = table.find(VIEWS, state.view) or 1
		state.view = VIEWS[(at - 1 + step) % #VIEWS + 1]
		return true
	end
	if name == "r" then
		if state.view == "images" then
			store.load_images(true)
		else
			store.detect()
			store.refresh()
		end
		return true
	end
	if name == "n" then
		new_device(state)
		return true
	end
	if state.view == "apps" then
		if name == "up" or name == "k" then
			move_app(state, -1)
		elseif name == "down" or name == "j" then
			move_app(state, 1)
		elseif name == "enter" then
			open_app(state, state.app_sel)
		elseif name == "a" then
			add_app(state)
		else
			return false
		end
		return true
	end
	if state.view == "images" then
		if name == "up" or name == "k" then
			move_image(state, -1)
		elseif name == "down" or name == "j" then
			move_image(state, 1)
		elseif name == "enter" then
			local img = find_image(state.image_sel)
			if img and not img.installed then
				store.download_image(cx, img, nil)
			end
		else
			return false
		end
		return true
	end
	if state.view ~= "devices" then
		return false
	end
	if name == "up" or name == "k" then
		move_selection(state, -1)
	elseif name == "down" or name == "j" then
		move_selection(state, 1)
	elseif name == "enter" then
		primary_action(state)
	elseif name == "s" then
		device_action(state, "stop", nil)
	elseif name == "c" then
		device_action(state, "cold", nil)
	elseif name == "p" then
		device_action(state, "shot", nil)
	elseif name == "i" then
		device_action(state, "install", nil)
	elseif name == "u" then
		device_action(state, "url", nil)
	elseif name == "e" then
		device_action(state, "rename", nil)
	elseif name == "w" then
		device_action(state, "wipe", nil)
	elseif name == "d" or name == "delete" or name == "backspace" then
		device_action(state, "delete", nil)
	elseif name == "o" then
		device_action(state, "beside", nil)
	else
		return false
	end
	return true
end

-- ---------------------------------------------------------------- block

local function main_view(state: State): Node
	local view: Node
	if state.view == "images" then
		view = images_view(state)
	elseif state.view == "apps" then
		view = apps_view(state)
	elseif state.view == "setup" then
		view = setup_view(state)
	else
		view = devices_view(state)
	end
	-- Grows to the block's height, so the devices view's split can fill what is left.
	return N("col", { gap = "lg", grow = 1 }, { head(state), nav(state), view })
end

local def: BlockDef<State> = {
	font = "sans",
	features = { "edit" :: "edit" },
	init = function(cx: BlockCx, _args: { string }, saved: any): State
		local s: State = {
			cx = cx,
			view = "devices",
			selected = nil,
			image_sel = nil,
			image_filter = "common",
			app_sel = nil,
			sheet = nil,
			prompt = nil,
			confirm = nil,
		}
		if type(saved) == "table" then
			if saved.view == "devices" or saved.view == "images" or saved.view == "apps" or saved.view == "setup" then
				s.view = saved.view
			end
			if type(saved.selected) == "string" then
				s.selected = saved.selected
			end
			if type(saved.image_filter) == "string" then
				s.image_filter = saved.image_filter
			end
			if type(saved.app_sel) == "string" then
				s.app_sel = saved.app_sel
			end
		end
		store.subscribe(cx)
		return s
	end,
	view = function(state: State, cx: BlockCx): BlockView
		state.cx = cx
		local dropped = store.take_apk_drop()
		if dropped then
			open_dropped_apk(state, dropped)
		end
		return { main = main_view(state), dock = dock(state), layer = layer(state) }
	end,
	title = function(_state: State): string?
		local running = 0
		for _, d in store.devices() do
			if d.state == "on" then
				running += 1
			end
		end
		return if running > 0 then "Emulators · " .. tostring(running) .. " running" else "Emulators"
	end,
	key = function(state: State, key: Key, cx: BlockCx): boolean?
		state.cx = cx
		return on_key(state, key)
	end,
	event = function(state: State, ev: UiEvent, cx: BlockCx)
		state.cx = cx
		on_event(state, ev)
	end,
	save = function(state: State): any
		return {
			view = state.view,
			selected = state.selected or tern.json.null,
			image_filter = state.image_filter,
			app_sel = state.app_sel or tern.json.null,
		}
	end,
}
M.def = def

return M
