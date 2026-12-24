--!strict
-- The window half (window.luau registers it): the palette commands, and the link route that
-- shows a device's screen page (served by tern-avdpad-bridge on the host's 127.0.0.1) in a browser block
-- docked beside the pane instead of the system browser. A browser block in a pane of a remote
-- session loads the remote machine's localhost, so the page works when the host is another
-- machine too; a system browser would load this machine's.
--
-- This half talks to the host half only through `cx.hosts:send` to the window's current host
-- (answered by lib/store.luau's window channel): kv, files and processes here are this
-- machine's, not the host's. "Open device screen" works without a console: it lists the devices,
-- asks the host to start the picked one when it is off, and opens its page once the bridge
-- serves it.

local M = {}

local util = require("./util")

local KIND = "tern-avdpad.console"
-- How long to wait for the host's listing, and for a device to boot.
local LIST_WAIT_MS = 30 * 1000
local BOOT_WAIT_MS = 5 * 60 * 1000

type LiveDevice = {
	id: string,
	name: string,
	os: string,
	model: string,
	state: string,
	available: boolean,
	url: string?,
}

type Live = {
	devices: { LiveDevice },
	bridge: string?,
	bridge_error: string?,
}

-- The console block open in this session, if any.
local function console_pane(cx: WindowCx): number?
	for _, p in cx.session:panes() do
		if p.block == KIND then
			return p.pane
		end
	end
	return nil
end

-- Focuses the console if one is open in this session, else opens one in a split to the right of
-- the focused pane.
local function open_console(cx: WindowCx)
	local pane = console_pane(cx)
	if pane then
		cx.layout:focus(pane)
		return
	end
	if cx:new_block(KIND, {}, "beside") == nil then
		cx:toast("error", "Emulator not ready", "The host has not loaded the tern-avdpad plugin")
	end
end

-- Shows a screen page in a browser block beside `owner`, focusing the one already showing it.
-- With Settings › General › Links set to the default browser, Tern refuses docked browser blocks
-- (kind "unsupported") but still opens a picture-in-picture one, so the page opens that way and
-- is docked beside `owner`: it stays in Tern either way.
local function show_screen(cx: WindowCx, url: string, owner: number?)
	cx.browser:call({ op = "blocks" }):next(function(result, _err, cx2)
		if cx2 == nil then
			return
		end
		local ok = if result then result.ok else nil
		local blocks = if ok then ok.blocks or ok else nil
		if type(blocks) == "table" then
			for _, b in blocks do
				if type(b) == "table" and b.url == url and type(b.block) == "number" then
					cx2.layout:focus(b.block)
					return
				end
			end
		end
		cx2.browser:call({ op = "open", owner = owner, url = url, how = "beside" }):next(function(r, err, cx3)
			if cx3 == nil then
				return
			end
			local e = if r then r.error else nil
			if err == nil and e and e.kind == "unsupported" and owner ~= nil then
				cx3.browser:call({ op = "open", owner = owner, url = url }):next(function(r2, err2, cx4)
					if cx4 == nil then
						return
					end
					local block = if r2 and r2.ok then r2.ok.block else nil
					if type(block) == "number" then
						cx4.layout:dock(block, owner, "right", { focus = true })
						return
					end
					cx4:toast("error", "Could not open the device screen", err2 or (if r2 and r2.error then r2.error.message else nil))
				end)
				return
			end
			local failure = err or (if e then e.message else nil)
			if failure then
				cx3:toast("error", "Could not open the device screen", failure)
			end
		end)
	end)
end

-- Opens a device's screen, asking the host to start the device (or attach it to the bridge)
-- first when its page isn't served yet.
local function launch(cx: WindowCx, d: LiveDevice)
	if not d.available then
		cx:toast("error", "Could not start " .. d.name, "No system image or runtime for it, open the emulator console")
		return
	end
	if d.url then
		show_screen(cx, d.url, cx.session:focused())
		return
	end
	local name = d.name
	cx:toast("info", (if d.state == "off" then "Starting " else "Connecting to ") .. name, "It opens beside the pane once the screen is ready")
	cx.hosts:send(nil, { op = "open", device = d.id }, { timeout_ms = BOOT_WAIT_MS }):next(function(r, err, cx2)
		if cx2 == nil then
			return
		end
		if type(r) == "table" and type(r.url) == "string" then
			show_screen(cx2, r.url, cx2.session:focused())
		elseif type(r) == "table" and type(r.error) == "table" then
			cx2:toast("error", r.error.text, r.error.sub)
		else
			cx2:toast("error", "Could not open the screen of " .. name, err)
		end
	end)
end

-- The apksim engine's apps: a picker over the host's catalog, then the app's page beside the pane.
-- apksim serves that page itself (it is its own page, so its WebSocket accepts the block's origin),
-- and the page keeps the token in memory for the session: the URL the host returns carries it.
local function open_app_screen(cx: WindowCx)
	cx.hosts:send(nil, { op = "apksim" }, { timeout_ms = LIST_WAIT_MS }):next(function(snap, err, cx2)
		if cx2 == nil then
			return
		end
		if type(snap) ~= "table" then
			cx2:toast("error", "Emulator not ready", err or "The host has not loaded the tern-avdpad plugin")
			return
		end
		local apps: { any } = if type(snap.apps) == "table" then snap.apps else {}
		local items: { PickItem } = {}
		local by_id: { [string]: any } = {}
		for _, app in apps do
			if type(app) == "table" and type(app.id) == "string" then
				by_id[app.id] = app
				table.insert(items, {
					label = app.name or app.id,
					detail = "run by apksim, no virtual device",
					group = "APK apps",
					icon = "box",
					device = app.id,
				})
			end
		end
		table.insert(items, {
			label = "Open the apksim catalog",
			detail = "Its own page: sessions, devices, uploads",
			group = "Manage",
			icon = "dock-right",
		})
		local ready = snap.status == "ready"
		if not ready then
			table.insert(items, {
				label = if snap.status == "error" then "apksim is unavailable" else "apksim starts on its own",
				detail = if snap.status == "error" then (snap.error or "") else "",
				group = "Manage",
				icon = "warn",
			})
		end
		if #items == 0 then
			cx2:toast("info", "No APK apps yet", "Add an .apk on the console's Apps tab")
			return
		end
		cx2:pick({ items = items, placeholder = "Which app's screen to open", icon = "box", action = "Open" }):next(
			function(item, _e, cx3)
				if item == nil or cx3 == nil then
					return
				end
				local app = if type(item.device) == "string" then by_id[item.device] else nil
				local id = if app then app.id else nil
				cx3.hosts:send(nil, { op = "apksim", app = id }, { timeout_ms = BOOT_WAIT_MS }):next(function(r, e2, cx4)
					if cx4 == nil then
						return
					end
					local url = if r and r.error == nil and type(r.url) == "string" then r.url else nil
					if url then
						show_screen(cx4, url, cx4.session:focused())
					elseif r and type(r.error) == "table" then
						cx4:toast("error", r.error.text, r.error.sub)
					else
						cx4:toast("error", "Could not open the app's screen", e2)
					end
				end)
			end
		)
	end)
end

local STATE_WORD: { [string]: string } = {
	on = "running",
	booting = "Starting…",
	stopping = "Stopping…",
	off = "Stopped",
}

local function rank(d: LiveDevice): number
	if not d.available then
		return 3
	end
	return if d.state == "on" then 0 elseif d.state == "off" then 2 else 1
end

local function choose(cx: WindowCx, snap: Live)
	-- Decoded JSON arrays refuse table.clone: copy by hand.
	local list: { LiveDevice } = {}
	local order: { [LiveDevice]: number } = {}
	for i, d in snap.devices do
		list[i] = d
		order[d] = i
	end
	table.sort(list, function(a, b)
		local ra, rb = rank(a), rank(b)
		if ra ~= rb then
			return ra < rb
		end
		return order[a] < order[b]
	end)
	local items: { PickItem } = {}
	local by_id: { [string]: LiveDevice } = {}
	for _, d in list do
		local state = if d.available then STATE_WORD[d.state] or d.state else "Unavailable"
		by_id[d.id] = d
		table.insert(items, {
			label = d.name,
			detail = d.os .. " · " .. state,
			group = if d.state == "on" then "Running" else "Other devices (picked ones start)",
			icon = "mi-android",
			device = d.id,
		})
	end
	table.insert(items, { label = "Open emulator console", detail = "Create, delete, images and setup", group = "Manage", icon = "dock-right" })
	cx:pick({ items = items, placeholder = "Which device's screen to open", icon = "vibrate", action = "Open" }):next(
		function(item, _err, cx2)
			if item == nil or cx2 == nil then
				return
			end
			local d = if type(item.device) == "string" then by_id[item.device] else nil
			if d then
				launch(cx2, d)
			else
				open_console(cx2)
			end
		end
	)
end

-- The picker, over the host's fresh listing.
local function open_screen(cx: WindowCx)
	cx.hosts:send(nil, { op = "list" }, { timeout_ms = LIST_WAIT_MS }):next(function(snap, err, cx2)
		if cx2 == nil then
			return
		end
		if type(snap) ~= "table" or type(snap.devices) ~= "table" then
			cx2:toast("error", "Emulator not ready", err or "The host has not loaded the tern-avdpad plugin")
			return
		end
		choose(cx2, snap :: Live)
	end)
end

-- A device page: http://127.0.0.1:<port>/<token>/screen/<device id>.
local function is_screen_page(url: string): boolean
	return string.match(url, "^http://127%.0%.0%.1:%d+/%x+/screen/[^?#]+$") ~= nil
end

-- An apksim page: http://127.0.0.1:<port>/?token=…[&app=<app id>].
local function is_apksim_page(url: string): boolean
	return string.match(url, "^http://127%.0%.0%.1:%d+/%?token=[%w%-]+") ~= nil
end

function M.register()
	tern.command({
		id = "screen",
		title = "tern-avdpad: Open Device Screen",
		icon = "vibrate",
		run = open_screen,
	})

	tern.command({
		id = "open",
		title = "tern-avdpad: Open Console",
		icon = "vibrate",
		run = open_console,
	})

	tern.command({
		id = "apksim",
		title = "tern-avdpad: Open App Screen (apksim)",
		icon = "box",
		run = open_app_screen,
	})

	tern.route.link(function(req: LinkRequest, cx: WindowCx): RouteDecision?
		if not is_screen_page(req.url) and not is_apksim_page(req.url) then
			return nil
		end
		show_screen(cx, req.url, req.pane)
		return { handled = true }
	end)

	-- An .apk dropped on a block: hand it to the console, which opens the APK picker on it.
	tern.route.open(function(req: OpenRequest, cx: WindowCx): RouteDecision?
		if req.origin ~= "drop" or not util.ends(string.lower(req.path), ".apk") then
			return nil
		end
		open_console(cx)
		cx.hosts:send(nil, { op = "apk_drop", path = req.path }, { timeout_ms = 5000 }):next(function() end)
		return { handled = true }
	end)
end

return M
