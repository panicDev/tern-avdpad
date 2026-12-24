--!strict
-- The console block end to end against a fake machine: an Android SDK with one AVD, scripted
-- adb, an installed screen bridge. Covers the device list, starting an AVD until the screen
-- bridge attaches it, the create sheet, the delete confirmation, the other views and the saved
-- state.

local F = require("./fake_tern")
local harness = require("./harness")

local function eq(a: any, b: any, msg: string?)
	if a ~= b then
		error(`{msg or "eq"}: expected {tostring(b)}, got {tostring(a)}`, 2)
	end
end

local function ok(out: string?): any
	return { status = 0, stdout = out or "", stderr = "", timed_out = false }
end

local HOME = "/home/test"
local SDK = "/sdk"
local AVD = "Pixel_8_API_35"
local RUNNING = HOME .. "/Library/Caches/TemporaryItems/avd/running"
local EMULATOR = SDK .. "/emulator/emulator"
local ADB = SDK .. "/platform-tools/adb"
local IMAGE = "system-images/android-35/google_apis_playstore/arm64-v8a/"

type World = { env: any, def: any, cx: any, st: any, booted: boolean }

local function setup(saved: any?): World
	local env = F.new({ env = { HOME = HOME, PATH = "/usr/bin:/bin", ANDROID_HOME = SDK } })
	local w: World = { env = env, def = nil, cx = nil, st = nil, booted = false }
	env.files[EMULATOR] = "#!"
	-- An Apple Silicon emulator build: the host takes arm64 images.
	env.files[SDK .. "/emulator/qemu/darwin-aarch64/qemu-system-aarch64"] = "#!"
	env.files[ADB] = "#!"
	env.files[SDK .. "/" .. IMAGE .. "source.properties"] = table.concat({
		"Pkg.Desc=Google Play ARM 64 v8a System Image",
		"Pkg.Revision=9",
		"AndroidVersion.ApiLevel=35",
		"SystemImage.Abi=arm64-v8a",
		"SystemImage.TagId=google_apis_playstore",
		"SystemImage.TagDisplay=Google Play",
		"",
	}, "\n")
	env.files[HOME .. "/.android/avd/" .. AVD .. ".ini"] =
		"avd.ini.encoding=UTF-8\npath=" .. HOME .. "/.android/avd/" .. AVD .. ".avd\ntarget=android-35\n"
	env.files[HOME .. "/.android/avd/" .. AVD .. ".avd/config.ini"] = table.concat({
		"avd.ini.displayname=Pixel 8 API 35",
		"image.sysdir.1=" .. IMAGE,
		"hw.device.name=pixel_8",
		"hw.lcd.width=1080",
		"hw.lcd.height=2400",
		"hw.lcd.density=420",
		"hw.ramSize=2048",
		"disk.dataPartition.size=6442450944",
		"abi.type=arm64-v8a",
		"tag.id=google_apis_playstore",
		"tag.display=Google Play",
		"",
	}, "\n")
	-- An installed screen bridge, so a running device gets one without building.
	env.files["/data/bin/tern-avdpad-bridge"] = "#!"
	env.process = function(argv: { string }, _o: any): any
		if argv[1] == ADB and argv[6] == "sys.boot_completed" then
			return ok(if w.booted then "1\n" else "\n")
		end
		return ok("")
	end
	harness.fresh(env)
	require("../lib/store").serve()
	w.def = require("../lib/ui").def
	w.cx = env.cx(1)
	w.st = w.def.init(w.cx, {}, saved)
	env.advance(10)
	return w
end

local function view(w: World): any
	local v = w.def.view(w.st, w.cx)
	for _, region in { "main", "dock", "layer" } do
		if v[region] then
			F.check_keys(v[region], region)
		end
	end
	return v
end

local function key(w: World, name: string, extra: { [string]: any }?): any
	local k: { [string]: any } = { name = name, ctrl = false, alt = false, shift = false, meta = false }
	local ex: { [string]: any } = extra or {}
	for kk, vv in ex do
		k[kk] = vv
	end
	return w.def.key(w.st, k, w.cx)
end

local function find(n: any, pred: (any) -> boolean): any
	local hit = nil
	F.walk(n, function(x)
		if hit == nil and pred(x) then
			hit = x
		end
	end)
	return hit
end

local function kind(n: any, k: string): any
	return find(n, function(x)
		return x.k == k
	end)
end

-- Text of every table cell in the tree (F.text reads node props, not cells).
local function cells_text(n: any): string
	local out: { string } = {}
	local function add(v: any)
		if type(v) == "string" then
			table.insert(out, v)
		elseif type(v) == "table" then
			if type(v.t) == "string" then
				table.insert(out, v.t)
			elseif type(v.text) == "string" then
				table.insert(out, v.text)
			elseif type(v.badge) == "table" then
				add(v.badge.text)
			else
				for _, s in v do
					add(s)
				end
			end
		end
	end
	F.walk(n, function(x)
		if x.k == "table" then
			for _, r in x.p.rows do
				for _, c in r.cells do
					add(c)
				end
			end
		end
	end)
	return table.concat(out, " ")
end

-- The engine card's key/value rows as one string (`F.text` reads node props, not `items`).
local function kv_text(n: any): string
	local out: { string } = {}
	F.walk(n, function(x)
		if x.k == "kv" then
			for _, pair in x.p.items do
				table.insert(out, tostring(pair[1]))
				for _, s in pair[2] do
					table.insert(out, if type(s) == "string" then s else s.t)
				end
			end
		end
	end)
	return table.concat(out, " ")
end

local function call_with(env: any, pred: (argv: { string }) -> boolean): { string }?
	for _, c in env.calls do
		if pred(c.argv) then
			return c.argv
		end
	end
	return nil
end

local function has(argv: { string }, s: string): boolean
	return table.find(argv, s) ~= nil
end

-- ---------------------------------------------------------------- the list

do
	local w = setup()
	local v = view(w)
	local tbl = kind(v.main, "table")
	assert(tbl, "device table")
	local ids: { string } = {}
	for _, r in tbl.p.rows do
		table.insert(ids, r.id)
	end
	eq(#ids, 1, "one AVD")
	eq(ids[1], "android:" .. AVD, "AVD listed")
	eq(tbl.p.selected, ids[1], "first row selected")
	local names: { [string]: string } = {}
	for _, r in tbl.p.rows do
		names[r.id] = r.cells.name.text
	end
	eq(names["android:" .. AVD], "Pixel 8 API 35", "AVD display name shown")
	-- The selected device's card: its name and the one primary action.
	assert(string.find(F.text(v.main), "Pixel 8 API 35", 1, true), "detail card")
	local primary = find(v.main, function(x)
		return x.k == "button" and x.p and x.p.variant == "primary"
	end)
	assert(primary and primary.p.text == "Start", "start is the primary action")

	-- Android is the only platform left: the platform filter keys are gone, not merely inert.
	eq(key(w, "2"), false, "no platform filter key")
	eq(key(w, "3"), false, "no platform filter key")
	eq(#kind(view(w).main, "table").p.rows, 1, "still the one AVD")

	-- Down moves the selection, clamped at the end.
	key(w, "down")
	eq(kind(view(w).main, "table").p.selected, "android:" .. AVD, "selection clamps")
	eq(key(w, "x"), false, "unbound key changes nothing")

	-- The bar says where the AVDs live.
	assert(string.find(F.text(v.main), "1 device", 1, true), "device count in the bar")
	assert(string.find(F.text(v.main), "AVD", 1, true), "avd home in the bar")
end

-- ---------------------------------------------------------------- start → booted → bridge

do
	local w = setup()
	local env = w.env
	w.def.event(w.st, { ev = "select", id = "main.devices.panes.table", item = "android:" .. AVD }, w.cx)
	key(w, "enter")
	env.drain()
	local launch = call_with(env, function(argv)
		return has(argv, "-avd") and has(argv, AVD)
	end)
	assert(launch, "emulator launched")
	assert(has(launch :: { string }, "-qt-hide-window"), "own window hidden by default")
	assert(has(launch :: { string }, "-grpc"), "gRPC enabled for the bridge")
	assert(string.find(F.text(view(w).main), "Starting…", 1, true), "shown as booting")

	-- The emulator writes its discovery file, then Android finishes booting.
	env.files[RUNNING .. "/pid_4242.ini"] = "port.serial=5554\nport.adb=5555\navd.name=" .. AVD .. "\ngrpc.port=8554\ngrpc.token=tok\n"
	w.booted = true
	env.advance(5000)
	env.advance(5000)
	local v = view(w)
	assert(string.find(cells_text(v.main), "Running", 1, true), "shown as running")

	-- The bridge started for the running device; once ready it is told to attach it.
	local child = env.spawns[#env.spawns]
	assert(child and child.argv[1] == "/data/bin/tern-avdpad-bridge" and child.argv[2] == "serve", "bridge spawned")
	local adb_at = table.find(child.argv, "--adb")
	assert(adb_at and child.argv[adb_at + 1] == ADB, "bridge gets adb for Android paste")
	child.out('{"ev":"ready","port":5000,"version":"0.2.0"}')
	env.drain()
	local attach = nil
	for _, line in child.written do
		if string.find(line, '"op":"attach"', 1, true) then
			attach = line
		end
	end
	assert(attach, "device attached")
	assert(string.find(attach :: string, "emulator-5554", 1, true), "attach carries the serial")
	assert(string.find(attach :: string, "8554", 1, true), "attach carries the gRPC port")
	assert(string.find(attach :: string, "android:Pixel_8_API_35", 1, true), "attach carries the device id")

	-- The screen is never drawn inside the card: a remote window would load its own localhost.
	-- Enter opens the page through the window's link route, into a browser block beside.
	eq(kind(view(w).main, "web"), nil, "no inline screen")
	key(w, "enter")
	eq(#w.cx.opened, 1, "opened beside")
	assert(string.find(w.cx.opened[1], "^http://127%.0%.0%.1:5000/%x+/screen/android%%3APixel_8_API_35$"), "page url " .. w.cx.opened[1])

	-- `i` opens the APK picker on this device; the chosen file goes to adb install.
	local apk = HOME .. "/Downloads/app.apk"
	env.files[apk] = "PK"
	w.cx.cwd = HOME .. "/Downloads"
	key(w, "i")
	assert(w.st.picker and w.st.picker.what == "install", "install picker opens")
	eq(w.st.picker.target, "android:" .. AVD, "the picker belongs to the device")
	eq(w.st.picker.dir, HOME .. "/Downloads", "the picker starts in the pane's folder")
	local po = kind(view(w).layer, "overlay")
	assert(po and po.p.head == "Install an APK", "picker titled for installing")
	eq(po.p.meta, "Pixel 8 API 35", "picker names the device")
	-- Enter chooses the only .apk, already selected.
	key(w, "enter")
	env.drain()
	eq(w.st.picker, nil, "picker closes after choosing")
	assert(call_with(env, function(argv)
		return argv[1] == ADB and has(argv, "install") and has(argv, apk)
	end), "adb install runs")

	-- s stops it through adb.
	key(w, "s")
	env.drain()
	assert(call_with(env, function(argv)
		return argv[1] == ADB and has(argv, "emu") and has(argv, "kill")
	end), "adb emu kill")
end

-- ---------------------------------------------------------------- create sheet

do
	local w = setup()
	local env = w.env
	key(w, "n")
	env.drain()
	local v = view(w)
	local sheet = kind(v.layer, "overlay")
	assert(sheet and sheet.p.head == "New Android virtual device", "android sheet opens")
	local last = w.cx.frames[#w.cx.frames]
	eq(last[1][2], "layer.sheet.name.input", "name field focused")
	-- No avdmanager here: the sheet offers the tools and can't submit.
	local notice = find(v.layer, function(x)
		return x.k == "empty" and x.p.title == "Command-line tools required"
	end)
	assert(notice, "tools notice")
	assert(find(notice, function(x)
		return x.k == "button" and x.p.actions and x.p.actions.click == "setup:cmdline-tools"
	end), "notice offers the install")
	local submit = find(v.layer, function(x)
		return x.k == "button" and x.p and x.p.key == "submit"
	end)
	assert(submit and submit.p.disabled, "submit disabled without avdmanager")

	-- Typing renames; Escape closes.
	local before = w.st.sheet.name.text
	key(w, "x", { text = "x" })
	eq(w.st.sheet.name.text, before .. "x", "typed into the name")
	eq(w.st.sheet.touched, true, "name no longer derived")
	key(w, "escape")
	eq(w.st.sheet, nil, "escape closes")
end

-- ---------------------------------------------------------------- delete confirmation

do
	local w = setup()
	key(w, "d")
	local v = view(w)
	assert(w.st.confirm, "confirm open")
	assert(string.find(F.text(v.dock), "Delete Pixel 8 API 35?", 1, true), "confirm strip in dock")
	key(w, "escape")
	eq(w.st.confirm, nil, "escape cancels")
	eq(w.env.files[HOME .. "/.android/avd/" .. AVD .. ".ini"] ~= nil, true, "nothing deleted on cancel")

	key(w, "d")
	key(w, "enter")
	w.env.drain()
	eq(w.env.files[HOME .. "/.android/avd/" .. AVD .. ".ini"], nil, "AVD ini removed without avdmanager")
	eq(w.env.files[HOME .. "/.android/avd/" .. AVD .. ".avd/config.ini"], nil, "AVD folder removed")
end

-- ---------------------------------------------------------------- apps view (apksim)

do
	local w = setup()
	local env = w.env
	key(w, "tab")
	key(w, "tab")
	eq(w.st.view, "apps", "tab twice → apps")

	-- Nothing in the catalog: the empty state carries the one action that fills it.
	local v = view(w)
	local empty = kind(v.main, "empty")
	assert(empty and empty.p.title == "No APKs in the catalog", "empty catalog")
	assert(find(empty, function(x)
		return x.k == "button" and x.p.actions and x.p.actions.click == "apksim:add"
	end), "empty state offers Add APK")
	-- No runtime on this machine: the card says so instead of offering a start it cannot do.
	assert(string.find(kv_text(v.main), "no Docker or Podman", 1, true), "missing runtime explained")

	-- `a` opens the APK picker; folders navigate and an .apk lands in the catalog.
	local apk_dir = HOME .. "/app/build/outputs/apk/debug"
	local apk = apk_dir .. "/app-debug.apk"
	env.files[apk] = "PK"
	key(w, "a")
	assert(w.st.picker and w.st.picker.what == "apksim", "picker opens for the catalog")
	eq(w.st.picker.dir, HOME, "starts at home without a pane folder")
	local pv = view(w)
	local po = kind(pv.layer, "overlay")
	assert(po and po.p.head == "Add an APK to apksim", "picker titled for the catalog")
	local ptbl = kind(pv.layer, "table")
	assert(ptbl, "folder table")
	local names = {}
	for _, row in ptbl.p.rows do
		table.insert(names, row.cells.name.text)
	end
	assert(table.find(names, "app/"), "folders listed with a trailing slash")

	-- Only folders show until one holds the APK; Enter on a folder descends.
	local function enter(name: string)
		w.def.event(w.st, { ev = "activate", id = "layer.picker.atable", item = name }, w.cx)
	end
	enter("app")
	eq(w.st.picker.dir, HOME .. "/app", "descended")
	enter("build")
	enter("outputs")
	enter("apk")
	enter("debug")
	eq(w.st.picker.dir, apk_dir, "in the APK's folder")
	-- The one .apk is selected; Escape leaves the picker without a change.
	key(w, "escape")
	eq(w.st.picker, nil, "escape closes the picker")

	-- The next open starts at the folder just browsed, so Enter takes the file already selected.
	key(w, "a")
	eq(w.st.picker.dir, apk_dir, "reopens at the remembered folder")
	key(w, "enter")
	env.drain()
	eq(w.st.picker, nil, "picker closes on success")
	eq(env.files["/data/apksim/catalog.txt"], apk .. "\n", "catalog written")

	v = view(w)
	local tbl = kind(v.main, "table")
	assert(tbl, "app table")
	eq(#tbl.p.rows, 1, "one app")
	eq(tbl.p.rows[1].id, apk, "the path is the row id")
	eq(tbl.p.rows[1].cells.name.text, "app-debug.apk", "named by its file")
	eq(tbl.p.rows[1].cells.name.dot, "muted", "dotted as unserved until the server names it")

	-- Down selects it; with no id yet the app cannot be opened and the console says why.
	key(w, "down")
	eq(w.st.app_sel, apk, "selected")
	key(w, "enter")
	local t = w.cx.toasts[#w.cx.toasts]
	eq(t.text, "That app is not served yet", "unserved app explained")
	eq(#w.cx.opened, 0, "nothing opened")

	-- The same APK again keeps the picker open with the reason.
	w.cx.cwd = apk_dir
	key(w, "a")
	eq(w.st.picker.dir, apk_dir, "reopens in the pane's folder")
	key(w, "enter")
	env.drain()
	assert(w.st.picker ~= nil, "picker stays open")
	eq(w.st.picker.error, "That APK is already in the list", "refusal in the picker")
	key(w, "escape")

	-- The last folder used is remembered in the plugin state and preferred over the pane's folder.
	eq(env.kv.apk_dir, apk_dir, "last folder kept in the plugin state")
	w.cx.cwd = HOME
	key(w, "a")
	eq(w.st.picker.dir, apk_dir, "reopens at the remembered folder")
	key(w, "escape")

	-- A remembered folder that is gone falls back to the pane's folder.
	env.kv.apk_dir = "/nowhere/moved"
	key(w, "a")
	eq(w.st.picker.dir, HOME, "falls back when the remembered folder is gone")
	key(w, "escape")

	-- An .apk dropped on the block opens the picker with that file selected; Enter adds it.
	local dropped = HOME .. "/Drops/sample.apk"
	env.files[dropped] = "PK"
	w.cx.cwd = HOME
	require("../lib/store").apk_drop(dropped)
	view(w)
	eq(w.st.view, "apps", "a dropped APK shows the apps view")
	assert(w.st.picker ~= nil, "the drop opens the picker")
	eq(w.st.picker.dir, HOME .. "/Drops", "the drop starts in its folder")
	eq(w.st.picker.sel, 1, "the dropped file is selected")
	key(w, "enter")
	env.drain()
	eq(w.st.picker, nil, "picker closes on add")
	assert(string.find(env.files["/data/apksim/catalog.txt"], "sample.apk", 1, true), "dropped APK in the catalog")

	-- A drop on the block's middle arrives as a paste of the path and opens the picker too.
	local center = HOME .. "/Center/center.apk"
	env.files[center] = "PK"
	eq(key(w, "paste", { text = center }), true, "the middle-drop paste is handled")
	eq(w.st.view, "apps", "the middle drop shows the apps view")
	assert(w.st.picker ~= nil, "the middle drop opens the picker")
	eq(w.st.picker.dir, HOME .. "/Center", "the middle drop starts in its folder")
	eq(w.st.picker.sel, 1, "the middle-dropped file is selected")
	key(w, "escape")
	-- Any other paste is left to the block's normal handling.
	eq(key(w, "paste", { text = "/tmp/notes.txt" }), false, "a non-APK paste is ignored")
	eq(w.st.picker, nil, "no picker for a non-APK paste")
end

-- The catalog rows carry Remove; the running server's card opens its own page.
do
	local w = setup()
	local env = w.env
	local apk = HOME .. "/one.apk"
	local other = HOME .. "/two.apk"
	env.files[apk] = "PK"
	env.files[other] = "PK"
	env.files["/usr/bin/docker"] = "#!"
	env.fetch = function(url: string, _o: any): any
		if string.find(url, "/api/health", 1, true) then
			return { status = 200, headers = {}, body = "ok", timed_out = false }
		end
		return {
			status = 200,
			headers = {},
			body = '{"apksim":"0.104.0","apps":[{"id":"cae61f8f7fa","name":"one.apk"}],"sessions":[]}',
			timed_out = false,
		}
	end
	env.process = function(argv: { string }, _o: any): any
		if argv[2] == "run" then
			return ok("9f2c1ad4\n")
		elseif argv[2] == "port" then
			return ok("127.0.0.1:49153\n")
		end
		return ok()
	end
	local store = require("../lib/store")
	-- The runtime was probed at serve(), before this machine had Docker: probe again.
	local runtime = require("../lib/apksim").detect(true)
	eq(runtime and runtime.label, "Docker", "docker found")
	store.apksim_add(w.cx, apk)
	store.apksim_add(w.cx, other)
	store.apksim_start(w.cx)
	env.advance(2000)
	eq(store.apksim().status, "ready", "server up")
	key(w, "tab")
	key(w, "tab")
	eq(w.st.view, "apps", "on apps")
	local v = view(w)
	local rows = kind(v.main, "table").p.rows
	eq(#rows, 2, "both apps")
	eq(rows[1].cells.name.dot, "success", "the served one is dotted")
	eq(rows[1].cells.act.button.act, "apksim:open", "Open on the served row")
	eq(rows[2].cells.act[1].t, "Starts with the server", "the unserved one waits for the server")

	-- The engine card: running, with its own page and a stop.
	assert(string.find(kv_text(v.main), "0.104.0", 1, true), "version shown")
	assert(find(v.main, function(x)
		return x.k == "button" and x.p.actions and x.p.actions.click == "apksim:stop"
	end), "stop offered while running")
	assert(find(v.main, function(x)
		return x.k == "button" and x.p.actions and x.p.actions.click == "apksim:catalog"
	end), "the server's own page offered while running")

	-- The same page also opens in the machine's own browser, where Upload APK… gets a file picker.
	assert(find(v.main, function(x)
		return x.k == "button" and x.p.actions and x.p.actions.click == "apksim:browser"
	end), "own-browser button offered while running")
	w.def.event(w.st, { ev = "action", act = "apksim:browser" }, w.cx)
	env.drain()
	local opener = call_with(env, function(argv)
		return argv[1] == "open" and type(argv[2]) == "string" and string.find(argv[2], "^http://127%.0%.0%.1:49153/%?token=") ~= nil
	end)
	assert(opener, "the catalog opened in the system browser")

	-- Activating the row opens the app's page in the block's browser.
	w.def.event(w.st, { ev = "activate", id = "main.apps.atable", item = apk }, w.cx)
	eq(#w.cx.opened, 1, "page opened")
	assert(string.find(w.cx.opened[1], "^http://127%.0%.0%.1:49153/%?token="), "page url " .. w.cx.opened[1])
	assert(string.find(w.cx.opened[1], "app=cae61f8f7fa", 1, true), "the app's id in the url")

	-- The row menu's Remove drops it from the catalog.
	local removes = #w.env.calls
	w.def.event(w.st, { ev = "action", id = "main.apps.atable", item = other, act = "Remove" }, w.cx)
	env.drain()
	assert(#w.env.calls > removes, "a restart was asked for the change")
	eq(env.files["/data/apksim/catalog.txt"], apk .. "\n", "only the served app kept")
end

-- ---------------------------------------------------------------- other views and saving

do
	local w = setup()
	key(w, "tab")
	eq(w.st.view, "images", "tab → images")
	w.env.drain()
	local v = view(w)
	local atable = find(v.main, function(x)
		return x.k == "table" and x.p.key == "atable"
	end)
	assert(atable, "image table")
	local image_ids: { string } = {}
	for _, r in atable.p.rows do
		table.insert(image_ids, r.id)
	end
	eq(table.concat(image_ids, ","), "system-images;android-35;google_apis_playstore;arm64-v8a", "installed image listed without sdkmanager")
	assert(string.find(cells_text(v.main), "Android 15", 1, true), "Android image listed")

	key(w, "tab")
	eq(w.st.view, "apps", "tab → apps")
	v = view(w)
	assert(F.text(v.main):find("apksim", 1, true), "apksim engine card listed")

	key(w, "tab")
	eq(w.st.view, "setup", "tab → setup")
	v = view(w)
	local setup_text = cells_text(v.main)
	assert(string.find(setup_text, "Command-line tools", 1, true), "cmdline-tools row")
	assert(string.find(setup_text, "Platform-Tools", 1, true), "platform-tools row")
	key(w, "tab", { shift = true })
	eq(w.st.view, "apps", "shift+tab goes back")
	key(w, "tab", { shift = true })
	eq(w.st.view, "images", "shift+tab twice → images")

	-- The settings the Android-only plugin keeps: where the AVDs live, and the avdslim launch mode.
	key(w, "tab")
	key(w, "tab")
	eq(w.st.view, "setup", "back on setup")
	local prefs = F.text(view(w).main)
	assert(string.find(prefs, "AVD home folder", 1, true), "avd home pref")
	assert(string.find(prefs, "avdslim", 1, true), "slim launch switch")

	local saved = w.def.save(w.st)
	local again = setup(saved)
	eq(again.st.view, "setup", "view restored")
	eq((again.st :: any).filter, nil, "no platform filter in the state")
end

-- Flows show up as row menu entries and run through `apksim maestro`.
do
	local w = setup()
	local env = w.env
	local apk = HOME .. "/one.apk"
	env.files[apk] = "PK"
	env.files["/opt/homebrew/bin/apksim"] = "#!"
	env.files["/usr/bin/maestro"] = "#!"
	env.files["/usr/bin/adb"] = "#!"
	require("../lib/apksim").detect(true)
	local store = require("../lib/store")
	store.apksim_add(w.cx, apk)
	key(w, "tab")
	key(w, "tab")
	eq(w.st.view, "apps", "on apps")
	local rows = kind(view(w).main, "table").p.rows
	eq(#rows, 1, "one app")
	eq(#rows[1].menu, 1, "no flows, no run entries")
	eq(rows[1].menu[1], "Remove", "Remove only")
	assert(
		string.find(F.text(view(w).main), "show up as Run actions", 1, true),
		"the no-flow hint shows"
	)

	-- A flow in the data dir becomes the row's first menu entry and hides the hint.
	env.files["/data/apksim/flows/login.yaml"] = "flow"
	rows = kind(view(w).main, "table").p.rows
	eq(rows[1].menu[1], "Run login", "the flow is a menu entry")
	eq(rows[1].menu[2], "Remove", "Remove stays last")
	assert(
		not string.find(F.text(view(w).main), "show up as Run actions", 1, true),
		"the hint hides once a flow exists"
	)

	-- Picking it runs `apksim maestro` against this app's APK.
	w.def.event(w.st, { ev = "action", id = "main.apps.atable", item = apk, act = "Run login" }, w.cx)
	local ran = nil
	for _, c in env.calls do
		if c.argv[2] == "maestro" then
			ran = c
		end
	end
	assert(ran, "apksim maestro ran")
	eq((ran :: any).argv[3], apk, "the app's APK")
	eq((ran :: any).argv[4], "/data/apksim/flows/login.yaml", "the flow file")
	local busy = kind(view(w).main, "table").p.rows[1].cells.act
	assert(busy[1] and string.find(busy[1].t, "Running login.yaml", 1, true), "the row says what is running")
end

print("test_ui: ok")
