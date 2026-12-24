--!strict
-- The plugin's model, one per host VM and shared by every open console block: the Android SDK
-- environment, the devices with their live state, the catalogs a new device is made from
-- (system images, hardware profiles), running jobs (downloads, installs, builds) and the screen
-- bridge. Blocks subscribe with their cx and are re-rendered whenever anything here changes.
--
-- Device state is polled from the emulators' discovery files (cheap fs reads) plus one
-- `adb getprop sys.boot_completed` per booting emulator. An action marks its device `pending`
-- (booting / stopping) until the poll sees the change, so the list never flickers back to the
-- old state while a command is under way.
--
-- The window half (lib/window.luau) reaches this VM only through `cx.hosts:send`, which
-- host.luau's message hook hands to `M.message` (see "window channel"): the same whether that
-- window runs on this machine or on another one attached to it. Polling goes on while a console
-- is open, for HOLD_MS after an ask, and while any screen page is open.

local types = require("./types")
local util = require("./util")
local android = require("./android")
local bridge = require("./bridge")
local apksim = require("./apksim")

local M = {}

export type JobStatus = "running" | "done" | "failed" | "cancelled"

export type Job = {
	id: number,
	-- "image" | "create" | "tools" | "bridge" | "boot" | ...
	kind: string,
	title: string,
	sub: string?,
	progress: number?,
	status: JobStatus,
	error: string?,
	started: number,
	ended: number?,
	cancel: types.Cancel?,
	-- Device id or package the job is about.
	target: string?,
	lines: { string },
}

export type Pending = { state: types.DeviceState, since: number, act: string }

export type Settings = {
	-- SDK folder chosen by the user (nil: detect).
	sdk_root: string?,
	-- AVD home folder chosen by the user (nil: detect).
	avd_home: string?,
	-- Launch Android emulators with their own window too.
	window: boolean,
	-- Start emulators through the avdslim shim (slim, headless).
	slim: boolean,
	-- Folder screenshots go to.
	shot_dir: string,
}

local POLL_BUSY_MS = 1500
local POLL_IDLE_MS = 4000
local BOOT_TIMEOUT_MS = 6 * 60 * 1000
local STOP_TIMEOUT_MS = 60 * 1000
local CACHE_TTL_S = 12 * 3600
local JOB_LINGER_MS = 6000
local HOLD_MS = 5 * 60 * 1000

-- A window half's ask waiting for its answer (see "window channel").
type Waiter = {
	ev: HostMessage,
	op: "list" | "open" | "apksim",
	device: string?,
	-- "apksim": the app whose screen the window wants (nil: the catalog page).
	app: string?,
	-- "open": the device was looked at (and started when off) on a listing after the ask.
	started: boolean,
	-- "open": dropped unanswered after this; the window has stopped waiting by then.
	deadline: number,
	-- "open": an error no console could show, answered instead.
	failed: any?,
}

local S = {
	sdk = nil :: types.Sdk?,
	android = {} :: { types.Device },
	-- Android serials whose boot completed, and those being checked now.
	booted = {} :: { [string]: boolean },
	checking = {} :: { [string]: boolean },
	pending = {} :: { [string]: Pending },
	images = nil :: { types.Image }?,
	images_error = nil :: string?,
	images_loading = false,
	images_at = nil :: number?,
	profiles = nil :: { types.Profile }?,
	profiles_error = nil :: string?,
	profiles_loading = false,
	jobs = {} :: { Job },
	next_job = 1,
	subs = {} :: { [number]: BlockCx },
	-- The block that acted last: toasts with no block of their own go there.
	last_cx = nil :: BlockCx?,
	poll = nil :: TimerHandle?,
	flush = nil :: TimerHandle?,
	refreshed_at = nil :: number?,
	settings = nil :: Settings?,
	-- An .apk dropped on Tern, waiting for an open console block to pick it up.
	apk_drop = nil :: string?,
	started = false,
	-- Window channel: asks not answered yet, polling kept on until `hold_until`.
	waiters = {} :: { Waiter },
	hold_until = 0,
}

-- ---------------------------------------------------------------- settings

local function default_settings(): Settings
	return {
		sdk_root = nil,
		avd_home = nil,
		window = false,
		slim = false,
		shot_dir = util.home() .. "/Desktop",
	}
end

function M.settings(): Settings
	local cur = S.settings
	if cur then
		return cur
	end
	local s = default_settings()
	local ok, v = pcall(tern.kv.get, "settings")
	if ok and type(v) == "table" then
		if type(v.sdk_root) == "string" and v.sdk_root ~= "" then
			s.sdk_root = v.sdk_root
		end
		if type(v.avd_home) == "string" and v.avd_home ~= "" then
			s.avd_home = v.avd_home
		end
		if type(v.window) == "boolean" then
			s.window = v.window
		end
		if type(v.slim) == "boolean" then
			s.slim = v.slim
		end
		if type(v.shot_dir) == "string" and v.shot_dir ~= "" then
			s.shot_dir = v.shot_dir
		end
	end
	S.settings = s
	return s
end

function M.set_setting(key: string, value: any)
	local s: any = M.settings()
	s[key] = value
	pcall(tern.kv.set, "settings", {
		sdk_root = s.sdk_root,
		avd_home = s.avd_home,
		window = s.window,
		slim = s.slim,
		shot_dir = s.shot_dir,
	})
	if key == "shot_dir" then
		bridge.set_shot_dir(s.shot_dir)
	elseif key == "sdk_root" or key == "avd_home" then
		M.detect()
	end
	M.changed()
end

-- ---------------------------------------------------------------- subscribers

-- Defined in "window channel".
local answer_waiters: () -> ()
-- Defined below; settings changes restart the poll.
local schedule: () -> ()

local function flush_now()
	S.flush = nil
	for pane, cx in S.subs do
		local ok = pcall(function()
			cx:render()
		end)
		if not ok then
			S.subs[pane] = nil
		end
	end
	answer_waiters()
end

-- Re-renders every subscribed block on the next tick (several changes in one tick render once).
function M.changed()
	if S.flush == nil then
		S.flush = tern.timer(0, function()
			flush_now()
		end)
	end
end

-- An .apk dropped on a block: the window half hands it here, and an open console takes it.
function M.apk_drop(path: string)
	S.apk_drop = path
	M.changed()
end

function M.take_apk_drop(): string?
	local path = S.apk_drop
	S.apk_drop = nil
	return path
end

local function pane_alive(pane: number): boolean
	local ok, list = pcall(tern.pane.list)
	if not ok or type(list) ~= "table" then
		return true
	end
	for _, p in list do
		if p.pane == pane then
			return true
		end
	end
	return false
end

local function prune_subs(): boolean
	local any = false
	for pane in S.subs do
		if pane_alive(pane) then
			any = true
		else
			S.subs[pane] = nil
		end
	end
	return any
end

-- Shows a toast in `cx`'s windows, else in an open console's. With neither, an error answers the
-- windows waiting on an "open" ask instead.
function M.toast(cx: BlockCx?, level: ToastLevel, text: string, sub: string?)
	local target = cx
	local last = S.last_cx
	if target == nil and last and S.subs[last.pane] then
		target = last
	end
	if target then
		pcall(function()
			(target :: BlockCx):toast(level, text, sub)
		end)
		return
	end
	if level == "error" then
		for _, w in S.waiters do
			if w.op == "open" and w.failed == nil then
				w.failed = { error = { text = text, sub = sub } }
			end
		end
		M.changed()
	end
end

-- ---------------------------------------------------------------- jobs

function M.jobs(): { Job }
	return S.jobs
end

local function job_start(kind: string, title: string, target: string?): Job
	local j: Job = {
		id = S.next_job,
		kind = kind,
		title = title,
		sub = nil,
		progress = nil,
		status = "running",
		error = nil,
		started = tern.now(),
		ended = nil,
		cancel = nil,
		target = target,
		lines = {},
	}
	S.next_job += 1
	table.insert(S.jobs, 1, j)
	M.changed()
	return j
end

local function job_hooks(j: Job, done: (err: string?) -> ()): types.Hooks
	return {
		progress = function(p: number?, msg: string?)
			j.progress = p
			if msg and msg ~= "" then
				j.sub = msg
			end
			M.changed()
		end,
		line = function(text: string)
			table.insert(j.lines, text)
			if #j.lines > 200 then
				table.remove(j.lines, 1)
			end
		end,
		done = done,
	}
end

local function job_end(j: Job, err: string?)
	if j.status ~= "running" then
		return
	end
	j.ended = tern.now()
	j.cancel = nil
	if err == nil then
		j.status = "done"
		j.progress = 1
	elseif err == "Cancelled" then
		j.status = "cancelled"
	else
		j.status = "failed"
		j.error = err
	end
	-- Finished jobs leave the dock after a moment; failures stay until dismissed.
	if (j.status :: JobStatus) ~= "failed" then
		tern.timer(JOB_LINGER_MS, function()
			M.dismiss(j.id)
		end)
	end
	M.changed()
end

function M.cancel_job(id: number)
	for _, j in S.jobs do
		if j.id == id and j.status == "running" and j.cancel then
			local c = j.cancel
			j.cancel = nil
			c()
		end
	end
end

function M.dismiss(id: number)
	for i, j in S.jobs do
		if j.id == id and j.status ~= "running" then
			table.remove(S.jobs, i)
			M.changed()
			return
		end
	end
end

-- The running job about `target`, if any.
function M.job_for(target: string): Job?
	for _, j in S.jobs do
		if j.target == target and j.status == "running" then
			return j
		end
	end
	return nil
end

-- ---------------------------------------------------------------- environment

function M.sdk(): types.Sdk
	local cur = S.sdk
	if cur then
		return cur
	end
	local s = M.settings()
	local sdk = android.detect(s.sdk_root, s.avd_home)
	S.sdk = sdk
	return sdk
end

-- Detects the Android environment again (after installing tools or changing the SDK or AVD home).
function M.detect()
	local s = M.settings()
	S.sdk = android.detect(s.sdk_root, s.avd_home)
	S.images = nil
	S.images_at = nil
	S.profiles = nil
	M.changed()
end

-- ---------------------------------------------------------------- devices

function M.devices(): { types.Device }
	return S.android
end

function M.device(id: string?): types.Device?
	if id == nil then
		return nil
	end
	for _, d in S.android do
		if d.id == id then
			return d
		end
	end
	return nil
end

function M.pending(id: string): Pending?
	return S.pending[id]
end

function M.apksim(): apksim.Status
	return apksim.status()
end

function M.refreshed_at(): number?
	return S.refreshed_at
end

local function set_pending(id: string, state: types.DeviceState, act: string)
	S.pending[id] = { state = state, since = tern.now(), act = act }
	M.changed()
end

local function sort_devices(list: { types.Device })
	local rank = { on = "0", booting = "1", stopping = "1", off = "2" }
	util.sort_by(list, function(d: types.Device): string
		return (if d.available then "0" else "1") .. (rank[d.state] or "3") .. util.natural(d.name)
	end)
end

local function check_boot(sdk: types.Sdk, serial: string)
	if S.checking[serial] or S.booted[serial] then
		return
	end
	S.checking[serial] = true
	android.boot_completed(sdk, serial, function(booted: boolean)
		S.checking[serial] = nil
		if booted then
			S.booted[serial] = true
			M.refresh_android()
		end
	end)
end

-- Android: AVDs from disk, live state from discovery files (sync, cheap).
function M.refresh_android()
	local sdk = M.sdk()
	local avds = android.avds(sdk)
	local running = android.running(sdk)
	local now = tern.now()
	local live_serials: { [string]: boolean } = {}
	for _, d in avds do
		local name = string.sub(d.id, #"android:" + 1)
		local r = running[name]
		local p = S.pending[d.id]
		if r then
			live_serials[r.serial] = true
			d.serial = r.serial
			d.pid = r.pid
			d.grpc = r.grpc
			if S.booted[r.serial] then
				d.state = "on"
			else
				d.state = "booting"
				check_boot(sdk, r.serial)
			end
			if p and p.state == "stopping" then
				if now - p.since > STOP_TIMEOUT_MS then
					S.pending[d.id] = nil
				else
					d.state = "stopping"
				end
			elseif p and p.state == "booting" and d.state == "on" then
				S.pending[d.id] = nil
			end
		else
			if p and p.state == "booting" then
				if now - p.since > BOOT_TIMEOUT_MS then
					S.pending[d.id] = nil
				else
					d.state = "booting"
				end
			elseif p and p.state == "stopping" then
				S.pending[d.id] = nil
			end
		end
	end
	-- Forget boot results of emulators that are gone (the next boot reuses the serial).
	for serial in S.booted do
		if not live_serials[serial] then
			S.booted[serial] = nil
		end
	end
	sort_devices(avds)
	S.android = avds
	M.changed()
end

-- A booting AVD whose emulator never showed up: read why from its log.
local function boot_failure(d: types.Device): string?
	local name = string.sub(d.id, #"android:" + 1)
	local text = util.read(android.log_path(name), 256 * 1024)
	if text == nil then
		return nil
	end
	local lines: { string } = {}
	for _, line in util.lines(text) do
		if string.match(line, "ERROR") or string.match(line, "FATAL") or string.match(line, "[Ee]rror:") then
			table.insert(lines, util.trim(line))
		end
	end
	if #lines == 0 then
		return nil
	end
	return lines[#lines]
end

-- Starts the bridge once a device runs, and keeps its attached set in step.
function M.sync_bridge()
	local all = M.devices()
	local any_on = false
	for _, d in all do
		if d.state == "on" then
			any_on = true
			break
		end
	end
	if any_on and bridge.status() == "off" then
		bridge.start(function(ev)
			if ev and ev.ev == "screenshot" then
				if type(ev.path) == "string" then
					M.toast(nil, "success", "Screenshot saved", util.tilde(ev.path))
				else
					M.toast(nil, "error", "Screenshot failed", if type(ev.error) == "string" then ev.error else nil)
				end
			elseif ev and ev.ev == "shutdown" and type(ev.id) == "string" then
				-- The screen page's Power off button.
				M.stop(nil, ev.id)
			end
			M.changed()
		end, { adb = M.sdk().adb })
		bridge.set_shot_dir(M.settings().shot_dir)
	end
	bridge.sync(all)
end

function M.refresh()
	S.refreshed_at = tern.now()
	M.refresh_android()
	M.sync_bridge()
	-- apksim is a loopback HTTP server: only its own tab and the window channel's "open screen"
	-- need its status, and an off server costs no request.
	if apksim.status().status ~= "off" then
		apksim.refresh()
	end
end

local function busy(): boolean
	if next(S.pending) ~= nil then
		return true
	end
	for _, d in S.android do
		if d.state ~= "on" and d.state ~= "off" then
			return true
		end
	end
	for _, j in S.jobs do
		if j.status == "running" then
			return true
		end
	end
	return apksim.status().status == "starting"
end

-- Polling without a console: a window asked lately, a screen page is open, or apksim runs (its
-- session count and status are read from it).
local function held(): boolean
	return tern.now() < S.hold_until or bridge.viewers() > 0 or apksim.status().status == "ready"
end

schedule = function()
	if S.poll then
		return
	end
	S.poll = tern.timer(if busy() then POLL_BUSY_MS else POLL_IDLE_MS, function()
		S.poll = nil
		if not prune_subs() and not held() then
			return
		end
		-- Booting AVDs whose emulator died: report and drop the pending mark.
		for _, d in S.android do
			local p = S.pending[d.id]
			if p and p.state == "booting" and d.serial == nil and tern.now() - p.since > 8000 then
				local why = boot_failure(d)
				if why then
					S.pending[d.id] = nil
					M.toast(nil, "error", "Could not start " .. d.name, why)
				end
			end
		end
		M.refresh()
		schedule()
	end)
end

-- A block opened: render it on changes and keep polling while any block is open.
function M.subscribe(cx: BlockCx)
	S.subs[cx.pane] = cx
	S.last_cx = cx
	if not S.started then
		S.started = true
		M.detect()
	end
	M.refresh()
	schedule()
end

function M.unsubscribe(pane: number)
	S.subs[pane] = nil
end

-- Plugin unload: stop timers, jobs and the bridge.
function M.shutdown()
	if S.poll then
		S.poll:cancel()
		S.poll = nil
	end
	for _, j in S.jobs do
		if j.status == "running" and j.cancel then
			pcall(j.cancel)
		end
	end
	bridge.stop()
end

-- ---------------------------------------------------------------- window channel

-- The window half asks with `cx.hosts:send` (works from a window on another machine too, which
-- shares no kv or files with this one); each ask waits in S.waiters until it can be answered:
--   { op = "list" } → { devices, bridge, bridge_error } once the listing it started is in;
--   { op = "open", device } → starts the device when off, then { url } once its screen page is
--   served, or { error = { text, sub } } when it can't be.
-- Every ask keeps polling on for HOLD_MS, so the device a window waits on is seen to boot.

local function failure(text: string, sub: string?): any
	return { error = { text = text, sub = sub } }
end

-- apksim as the console's apksim view and the window half's picker show it.
function M.apksim_listing(): any
	local st = apksim.status()
	local apps: { any } = {}
	for _, app in st.apps do
		table.insert(apps, { id = app.id, name = app.name, path = app.path })
	end
	return {
		status = st.status,
		error = st.error,
		runtime = if st.runtime then st.runtime.label else nil,
		kind = if st.runtime then st.runtime.kind else nil,
		port = st.port,
		version = st.version,
		sessions = st.sessions,
		apps = tern.json.array(apps),
		url = apksim.url(nil),
		log = apksim.log(),
	}
end

-- The devices as the window half's picker shows them.
local function listing(): any
	local list: { any } = {}
	for _, d in M.devices() do
		table.insert(list, {
			id = d.id,
			name = d.name,
			os = d.os,
			model = d.model,
			state = d.state,
			available = d.available,
			url = bridge.url(d.id),
		})
	end
	return {
		devices = tern.json.array(list),
		bridge = bridge.status(),
		bridge_error = bridge.error(),
		apksim = M.apksim_listing(),
	}
end

-- An "open" ask's answer, nil while there is none yet. The first listing after the ask starts the
-- device when off; then it waits for the bridge to serve the device's page.
local function open_answer(w: Waiter): any?
	if w.failed then
		return w.failed
	end
	if w.op == "apksim" then
		local st = apksim.status()
		if st.status == "ready" then
			return { url = apksim.url(w.app) }
		end
		if st.status == "error" then
			return failure("apksim is unavailable", st.error)
		end
		if not w.started then
			w.started = true
			apksim.start(function(_err: string?) end)
		end
		return nil
	end
	local d = M.device(w.device)
	if d == nil then
		return failure("No such device", "It may have been deleted")
	end
	if not w.started then
		w.started = true
		if not d.available then
			return failure("Could not start " .. d.name, d.error)
		end
		if d.state == "off" then
			M.start(nil, d.id, nil)
			return nil
		end
	end
	local url = bridge.url(d.id)
	if url then
		return { url = url }
	end
	if bridge.status() == "error" then
		return failure("Screen bridge unavailable", bridge.error())
	end
	return nil
end

-- Answers the asks that can be, after each change.
answer_waiters = function()
	if #S.waiters == 0 then
		return
	end
	local now = tern.now()
	local snap: any = nil
	local keep: { Waiter } = {}
	for _, w in S.waiters do
		local reply: any = nil
		if w.op == "list" then
			snap = snap or listing()
			reply = snap
		elseif now < w.deadline then
			reply = open_answer(w)
		else
			continue
		end
		if reply == nil then
			table.insert(keep, w)
		else
			w.ev:reply(reply)
		end
	end
	S.waiters = keep
end

-- A window half's ask (host.luau's message hook); answered later through `ev:reply`.
function M.message(ev: HostMessage)
	local data = ev.data
	local op = if type(data) == "table" then data.op else nil
	if op == "list" then
		table.insert(S.waiters, { ev = ev, op = "list", device = nil, app = nil, started = false, deadline = 0, failed = nil })
	elseif op == "open" and type(data.device) == "string" then
		table.insert(S.waiters, {
			ev = ev,
			op = "open",
			device = data.device,
			app = nil,
			started = false,
			deadline = tern.now() + HOLD_MS,
			failed = nil,
		})
	elseif op == "apksim" then
		table.insert(S.waiters, {
			ev = ev,
			op = "apksim",
			device = nil,
			app = if type(data.app) == "string" then data.app else nil,
			started = false,
			deadline = tern.now() + HOLD_MS,
			failed = nil,
		})
		if type(data.app) == "string" then
			-- The app's screen: the server must be up for its page to exist.
			apksim.refresh()
		else
			-- The bare catalog/status listing is answered at once.
			ev:reply(M.apksim_listing())
			return
		end
	elseif op == "apk_drop" and type(data.path) == "string" then
		M.apk_drop(data.path)
		ev:reply(true)
		return
	else
		-- A window half of another version of this plugin.
		ev:reply(failure("Emulator plugin versions differ", "Update the tern-avdpad plugin on this machine and the remote host to the same version"))
		return
	end
	S.hold_until = tern.now() + HOLD_MS
	M.refresh()
	schedule()
end

-- Host start: one listing, restarting the bridge for devices already running.
function M.serve()
	S.started = true
	M.detect()
	apksim.set_notify(M.changed)
	apksim.adopt()
	M.refresh()
end

-- ---------------------------------------------------------------- catalogs

-- Android system images: installed ones at once, the downloadable list from sdkmanager
-- (cached for 12 hours in kv; `force` refetches).
function M.images(): ({ types.Image }?, string?, boolean)
	return S.images, S.images_error, S.images_loading
end

function M.load_images(force: boolean?)
	local sdk = M.sdk()
	if S.images_loading then
		return
	end
	if not force and S.images ~= nil then
		return
	end
	if not force then
		local ok, cached = pcall(tern.kv.get, "images")
		if ok and type(cached) == "table" and type(cached.at) == "number" and type(cached.list) == "table"
			and cached.root == sdk.root and os.time() - cached.at < CACHE_TTL_S then
			-- Installed state may have changed since: take it from disk.
			local installed: { [string]: types.Image } = {}
			for _, img in android.installed_images(sdk) do
				installed[img.id] = img
			end
			local list: { types.Image } = {}
			for _, img in cached.list do
				local local_img = installed[img.id]
				img.installed = local_img ~= nil
				img.path = if local_img then local_img.path else nil
				table.insert(list, img)
			end
			for id, img in installed do
				local found = false
				for _, c in list do
					if c.id == id then
						found = true
						break
					end
				end
				if not found then
					table.insert(list, img)
				end
			end
			S.images = list
			S.images_error = nil
			S.images_at = cached.at
			M.changed()
			return
		end
	end
	S.images = S.images or android.installed_images(sdk)
	S.images_loading = true
	M.changed()
	-- Without sdkmanager (or when it fails) the list still holds what is installed and `err` says why;
	-- only a full listing is cached.
	android.available_images(sdk, function(list, err)
		S.images_loading = false
		S.images = list or android.installed_images(sdk)
		S.images_error = err
		if list and err == nil then
			S.images_at = os.time()
			pcall(tern.kv.set, "images", { at = S.images_at, root = sdk.root, list = list })
		end
		M.changed()
	end)
end

function M.profiles(): ({ types.Profile }?, string?, boolean)
	return S.profiles, S.profiles_error, S.profiles_loading
end

function M.load_profiles()
	if S.profiles_loading or S.profiles ~= nil then
		return
	end
	S.profiles_loading = true
	M.changed()
	android.profiles(M.sdk(), function(list, err)
		S.profiles_loading = false
		S.profiles = list
		S.profiles_error = err
		M.changed()
	end)
end

-- ---------------------------------------------------------------- device actions

local function avd_name(d: types.Device): string
	return string.sub(d.id, #"android:" + 1)
end

local function done_toast(cx: BlockCx?, ok_text: string, fail_text: string): (err: string?) -> ()
	return function(err: string?)
		if err then
			M.toast(cx, "error", fail_text, err)
		elseif ok_text ~= "" then
			M.toast(cx, "success", ok_text)
		end
		M.refresh()
	end
end

-- Boots a device. Android `opts`: cold (full boot), wipe (factory reset first), window
-- (with its own emulator window too).
function M.start(cx: BlockCx?, id: string, opts: { cold: boolean?, wipe: boolean?, window: boolean? }?)
	local d = M.device(id)
	if d == nil or d.state ~= "off" then
		return
	end
	S.last_cx = cx or S.last_cx
	set_pending(id, "booting", "start")
	local o = opts or ({} :: { cold: boolean?, wipe: boolean?, window: boolean? })
	local s = M.settings()
	local window = if o.window ~= nil then o.window else s.window
	android.start(M.sdk(), avd_name(d), { cold = o.cold, wipe = o.wipe, window = window, slim = s.slim }, function(err)
		if err then
			S.pending[id] = nil
			M.toast(cx, "error", "Could not start " .. d.name, err)
		end
		M.refresh()
		schedule()
	end)
	schedule()
end

function M.stop(cx: BlockCx?, id: string)
	local d = M.device(id)
	if d == nil or d.state == "off" or d.state == "stopping" then
		return
	end
	set_pending(id, "stopping", "stop")
	local function finished(err: string?)
		if err then
			S.pending[id] = nil
			M.toast(cx, "error", "Could not stop " .. d.name, err)
		end
		M.refresh()
	end
	android.stop(M.sdk(), d.serial or "", d.pid, finished)
	schedule()
end

-- ---------------------------------------------------------------- apksim actions

-- The optional engine: an APK in a JVM instead of a virtual device. Its server is detached like
-- an emulator, so stopping it is an action of its own, never part of unload.

function M.apksim_start(cx: BlockCx?, done: ((err: string?) -> ())?)
	S.last_cx = cx or S.last_cx
	M.toast(cx, "info", "Starting apksim", "The first start pulls the image when Docker is the runtime")
	apksim.start(function(err: string?)
		if err then
			M.toast(cx, "error", "Could not start apksim", err)
		else
			M.toast(cx, "success", "apksim is running")
		end
		if done then
			done(err)
		end
		M.changed()
		schedule()
	end)
	M.changed()
end

function M.apksim_stop(cx: BlockCx?)
	S.last_cx = cx or S.last_cx
	apksim.stop(function()
		M.toast(cx, "success", "apksim stopped")
		M.changed()
		schedule()
	end)
	M.changed()
end

-- Restarts the server: the catalog is read once at startup, so edits need one.
function M.apksim_restart(cx: BlockCx?, done: ((err: string?) -> ())?)
	S.last_cx = cx or S.last_cx
	apksim.restart(function(err: string?)
		if err then
			M.toast(cx, "error", "Could not restart apksim", err)
		end
		if done then
			done(err)
		end
		M.changed()
		schedule()
	end)
end

-- A new APK joins the catalog; a running server is restarted to serve it.
function M.apksim_add(cx: BlockCx?, path: string): (boolean, string?)
	S.last_cx = cx or S.last_cx
	local ok, err = apksim.add(path)
	if not ok then
		return false, err
	end
	local name = util.basename(path)
	if apksim.status().status == "ready" then
		M.toast(cx, "info", "Restarting apksim for " .. name)
		apksim.restart(function(e: string?)
			if e then
				M.toast(cx, "error", "Restart failed", e)
			else
				M.toast(cx, "success", "Added " .. name)
			end
			M.changed()
			schedule()
		end)
	else
		M.toast(cx, "success", "Added " .. name, "It is served the next time apksim starts")
	end
	M.changed()
	return true, nil
end

function M.apksim_remove(cx: BlockCx?, path: string)
	local name = util.basename(path)
	if not apksim.remove(path) then
		return
	end
	if apksim.status().status == "ready" then
		apksim.restart(function(e: string?)
			if e then
				M.toast(cx, "error", "Restart failed", e)
			else
				M.toast(cx, "success", "Removed " .. name)
			end
			M.changed()
			schedule()
		end)
	else
		M.toast(cx, "success", "Removed " .. name)
	end
	M.changed()
end

-- Opens the catalog in the machine's own browser: the one place the page's Upload APK file
-- picker appears, since Tern's embedded browser shows no file chooser.
function M.apksim_external(cx: BlockCx?)
	local target = cx or S.last_cx
	local url = apksim.url(nil)
	if url == nil then
		M.toast(target, "info", "apksim is not serving yet", "Start it, then the catalog opens in your browser")
		return
	end
	local argv = if tern.runtime.os == "macos"
		then { "open", url }
		elseif tern.runtime.os == "windows" then { "cmd", "/c", "start", "", url }
		else { "xdg-open", url }
	util.run(argv, nil, function(r: util.Result)
		if r.status ~= 0 then
			M.toast(target, "error", "Could not open your browser", util.failure(r, "the browser"))
		end
	end)
end

-- Opens an app's page (the catalog's when `id` is nil) in Tern's browser: starts the server
-- when it is off, waiting for it to serve.
function M.apksim_open(cx: BlockCx?, id: string?)
	local target = cx or S.last_cx
	local url = apksim.url(id)
	if url then
		if target then
			target:open(url)
		end
		return
	end
	if apksim.status().status == "error" then
		M.toast(target, "error", "apksim is unavailable", apksim.status().error)
		return
	end
	M.apksim_start(target, function(err: string?)
		local u = if err == nil then apksim.url(id) else nil
		if u and target then
			target:open(u)
		end
	end)
end

-- Runs a Maestro flow (.yaml in the plugin data dir) against a catalog app: the engine
-- spawns its own instance for it, the serve page is not involved.
function M.apksim_flow(cx: BlockCx?, app_path: string, flow_path: string)
	S.last_cx = cx or S.last_cx
	M.toast(cx, "info", "Running " .. util.basename(flow_path), "Maestro drives the app; this can take a few minutes")
	apksim.flow(app_path, flow_path, function(err: string?)
		if err then
			M.toast(cx, "error", "Flow failed", err)
		else
			M.toast(cx, "success", "Flow finished", util.basename(flow_path) .. " passed on " .. util.basename(app_path))
		end
		M.changed()
		schedule()
	end)
	M.changed()
end

function M.apksim_flows(): { string }
	return apksim.flows()
end

function M.apksim_flows_dir(): string
	return apksim.flows_dir()
end

function M.apksim_flow_run(): { app: string, flow: string }?
	return apksim.flow_run()
end

-- Factory reset: removes user data. Off only.
function M.wipe(cx: BlockCx?, id: string)
	local d = M.device(id)
	if d == nil or d.state ~= "off" then
		return
	end
	local done = done_toast(cx, d.name .. " was factory reset", "Wipe failed")
	android.wipe(M.sdk(), avd_name(d), done)
end

function M.delete(cx: BlockCx?, id: string)
	local d = M.device(id)
	if d == nil or d.state ~= "off" then
		return
	end
	local done = done_toast(cx, "Deleted " .. d.name, "Delete failed")
	android.delete(M.sdk(), avd_name(d), done)
end

function M.rename(cx: BlockCx?, id: string, name: string)
	local d = M.device(id)
	local trimmed = util.trim(name)
	if d == nil or trimmed == "" or trimmed == d.name then
		return
	end
	local err = android.set_display_name(M.sdk(), avd_name(d), trimmed)
	if err then
		M.toast(cx, "error", "Rename failed", err)
	end
	M.refresh()
end

-- Installs an .apk.
function M.install(cx: BlockCx?, id: string, path: string)
	local d = M.device(id)
	if d == nil or d.state ~= "on" then
		return
	end
	local full = util.expand(util.trim(path))
	if not util.exists(full) then
		M.toast(cx, "error", "File not found", util.tilde(full))
		return
	end
	local j = job_start("install", "Installing " .. util.basename(full), id)
	j.sub = d.name
	local function finished(err: string?)
		job_end(j, err)
		if err then
			M.toast(cx, "error", "Install failed", err)
		else
			M.toast(cx, "success", "Installed to " .. d.name, util.basename(full))
		end
	end
	android.install_apk(M.sdk(), d.serial or "", full, finished)
end

function M.open_url(cx: BlockCx?, id: string, url: string)
	local d = M.device(id)
	local u = util.trim(url)
	if d == nil or d.state ~= "on" or u == "" then
		return
	end
	if not string.match(u, "^[%w+.-]+:") then
		u = "https://" .. u
	end
	local done = function(err: string?)
		if err then
			M.toast(cx, "error", "Could not open the link", err)
		end
	end
	android.open_url(M.sdk(), d.serial or "", u, done)
end

function M.screenshot(cx: BlockCx?, id: string)
	local d = M.device(id)
	if d == nil or d.state ~= "on" then
		return
	end
	local dir = M.settings().shot_dir
	util.mkdir(dir)
	local file = util.join(dir, d.name .. " " .. os.date("%Y-%m-%d %H.%M.%S") .. ".png")
	local done = function(err: string?)
		if err then
			M.toast(cx, "error", "Screenshot failed", err)
		else
			M.toast(cx, "success", "Screenshot saved", util.tilde(file))
		end
	end
	android.screenshot(M.sdk(), d.serial or "", file, done)
end

function M.set_dark(cx: BlockCx?, id: string, dark: boolean)
	local d = M.device(id)
	if d == nil or d.state ~= "on" then
		return
	end
	local done = function(err: string?)
		if err then
			M.toast(cx, "error", "Could not switch the appearance", err)
		end
	end
	android.set_dark(M.sdk(), d.serial or "", dark, done)
end

-- ---------------------------------------------------------------- creating devices

-- Downloads (when needed) the system image, then creates the AVD. `cb` gets the new device id.
function M.create_android(cx: BlockCx?, spec: types.AvdSpec, image: types.Image, cb: ((id: string?) -> ())?)
	local sdk = M.sdk()
	local id = "android:" .. spec.name
	local function create()
		local j = job_start("create", "Creating " .. (spec.display or spec.name), id)
		android.create(sdk, spec, function(err)
			job_end(j, err)
			if err then
				M.toast(cx, "error", "Could not create the device", err)
			else
				M.toast(cx, "success", "Created " .. (spec.display or spec.name))
			end
			M.refresh()
			if cb then
				cb(if err then nil else id)
			end
		end)
	end
	if image.installed then
		create()
		return
	end
	M.download_image(cx, image, function(ok)
		if ok then
			create()
		elseif cb then
			cb(nil)
		end
	end)
end

function M.download_image(cx: BlockCx?, image: types.Image, cb: ((ok: boolean) -> ())?)
	local existing = M.job_for(image.id)
	if existing then
		return
	end
	local j = job_start("image", "Downloading " .. image.version .. " · " .. image.tag_display, image.id)
	j.cancel = android.install_package(M.sdk(), { image.id }, job_hooks(j, function(err)
		job_end(j, err)
		if err and err ~= "Cancelled" then
			M.toast(cx, "error", "Could not download the system image", err)
		end
		if S.images then
			for _, img in S.images do
				if img.id == image.id and err == nil then
					img.installed = true
				end
			end
		end
		M.changed()
		if cb then
			cb(err == nil)
		end
	end))
end

function M.delete_image(cx: BlockCx?, image: types.Image)
	if not image.installed or image.path == nil then
		return
	end
	local path = util.join(M.sdk().root or "", image.path)
	local ok, err = util.remove(path)
	if not ok then
		M.toast(cx, "error", "Could not delete the image", err)
	else
		image.installed = false
		M.toast(cx, "success", "Deleted " .. image.version .. " · " .. image.tag_display)
	end
	M.changed()
end

-- ---------------------------------------------------------------- environment actions

-- Runs a setup row's action: "cmdline-tools", "platform-tools", "emulator", "bridge".
function M.setup_action(cx: BlockCx?, action: string)
	local sdk = M.sdk()
	if M.job_for("setup:" .. action) then
		return
	end
	local after = function(title: string): (err: string?) -> ()
		return function(err: string?)
			if err and err ~= "Cancelled" then
				M.toast(cx, "error", "Could not install " .. title, err)
			elseif err == nil then
				M.toast(cx, "success", "Installed " .. title)
			end
			M.detect()
			M.refresh()
		end
	end
	if action == "cmdline-tools" then
		local j = job_start("tools", "Installing Android command-line tools", "setup:" .. action)
		local finish = after("the Android command-line tools")
		j.cancel = android.install_cmdline_tools(sdk, job_hooks(j, function(err)
			job_end(j, err)
			finish(err)
		end))
	elseif action == "platform-tools" or action == "emulator" then
		local title = if action == "emulator" then "the Android emulator" else "Platform-Tools"
		local j = job_start("tools", "Installing " .. title, "setup:" .. action)
		local finish = after(title)
		j.cancel = android.install_package(sdk, { action }, job_hooks(j, function(err)
			job_end(j, err)
			finish(err)
		end))
	elseif action == "bridge" then
		if bridge.status() == "error" or bridge.status() == "off" then
			bridge.retry()
		end
		M.changed()
	end
end

return M
