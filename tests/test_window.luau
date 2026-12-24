--!strict
-- "Open device screen" without a console: the window half (window.luau) asks the host half
-- (host.luau's message hook, lib/store.luau's window channel) for its AVDs through
-- `cx.hosts:send`, asks it to start the picked one, and opens its screen page in a browser block
-- once the bridge serves it. Also the failure paths: a boot that died answered back, and no host.

local F = require("./fake_tern")
local harness = require("./harness")

local function eq(a: any, b: any, msg: string?)
	if a ~= b then
		error(`{msg or "eq"}: expected {tostring(b)}, got {tostring(a)}`, 2)
	end
end

local HOME = "/home/test"
local SDK = "/sdk"
local AVD = "Pixel_8_API_35"
local ID = "android:" .. AVD
local RUNNING = HOME .. "/Library/Caches/TemporaryItems/avd/running"
local EMULATOR = SDK .. "/emulator/emulator"
local ADB = SDK .. "/platform-tools/adb"
local IMAGE = "system-images/android-35/google_apis_playstore/arm64-v8a/"

type World = { env: any, win: any, booted: boolean, boot_fails: boolean }

-- A Mac with one shut-down AVD, an emulator, and an installed bridge; the host half serving, no
-- console open; a window with the window half loaded.
local function setup(serve: boolean): World
	local env = F.new({ env = { HOME = HOME, PATH = "/usr/bin:/bin", ANDROID_HOME = SDK } })
	local w: World = { env = env, win = nil, booted = false, boot_fails = false }
	env.files[EMULATOR] = "#!"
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
	env.files[HOME .. "/.android/avd/" .. AVD .. ".ini"] = "path=" .. HOME .. "/.android/avd/" .. AVD .. ".avd\ntarget=android-35\n"
	env.files[HOME .. "/.android/avd/" .. AVD .. ".avd/config.ini"] = table.concat({
		"avd.ini.displayname=Pixel 8 API 35",
		"image.sysdir.1=" .. IMAGE,
		"hw.device.name=pixel_8",
		"hw.lcd.width=1080",
		"hw.lcd.height=2400",
		"hw.lcd.density=420",
		"abi.type=arm64-v8a",
		"tag.id=google_apis_playstore",
		"",
	}, "\n")
	env.files["/data/bin/tern-avdpad-bridge"] = "#!"
	env.process = function(argv: { string }, _o: any): any
		if argv[1] == ADB and table.find(argv, "sys.boot_completed") then
			return { status = 0, stdout = if w.booted then "1\n" else "\n", stderr = "", timed_out = false }
		end
		return { status = 0, stdout = "", stderr = "", timed_out = false }
	end
	harness.fresh(env)
	if serve then
		local store = require("../lib/store")
		store.serve()
		env.tern.on("message", function(ev: any)
			store.message(ev)
		end)
	end
	require("../lib/window").register()
	w.win = env.window()
	env.timer_cx = w.win.cx
	env.advance(10)
	return w
end

local function item(pick: any, label: string): any
	for _, it in pick.opts.items do
		if it.label == label then
			return it
		end
	end
	error("no picker item " .. label)
end

local function last_op(w: World): any
	return w.win.browser_ops[#w.win.browser_ops]
end

local function launched(w: World): boolean
	for _, c in w.env.calls do
		if table.find(c.argv, "-avd") and table.find(c.argv, AVD) then
			return true
		end
	end
	return false
end

-- The emulator comes up: discovery file, then Android finishes booting.
local function boot(w: World)
	w.env.files[RUNNING .. "/pid_4242.ini"] = "port.serial=5554\nport.adb=5555\navd.name=" .. AVD .. "\ngrpc.port=8554\ngrpc.token=tok\n"
	w.booted = true
	w.env.advance(5000)
	w.env.advance(5000)
end

-- ---------------------------------------------------------------- off AVD: start, then open

do
	local w = setup(true)
	local env = w.env
	env.commands.screen.run(w.win.cx)
	eq(#w.win.picks, 0, "picker waits for the host's listing")
	env.advance(10)
	eq(w.win.sends[1].host, nil, "asks the window's current host")
	eq(w.win.sends[1].data.op, "list", "asks for the listing")
	eq(#w.win.picks, 1, "picker shows the host's listing")
	local pick = w.win.picks[1]
	local avd = item(pick, "Pixel 8 API 35")
	eq(avd.device, ID, "item carries the device id")
	assert(string.find(avd.detail, "Stopped", 1, true), "state in the detail: " .. avd.detail)
	assert(item(pick, "Open emulator console").device == nil, "console entry last")

	pick.answer.settle(avd)
	eq(w.win.toasts[#w.win.toasts].text, "Starting Pixel 8 API 35", "start announced")
	local ask = w.win.sends[2]
	eq(ask.data.op, "open", "asks the host to open it")
	eq(ask.data.device, ID, "for the picked device")
	env.advance(1000)
	assert(launched(w), "host launched the emulator for the ask")

	-- The next polls see it running and start the bridge; once ready, it attaches the device.
	boot(w)
	local child = env.spawns[#env.spawns]
	assert(child and child.argv[1] == "/data/bin/tern-avdpad-bridge", "bridge spawned without a console")
	local adb_at = table.find(child.argv, "--adb")
	assert(adb_at and child.argv[adb_at + 1] == ADB, "bridge gets adb for the paste channel")
	eq(#w.win.browser_ops, 0, "nothing opened before the page is served")
	child.out('{"ev":"ready","port":5000,"version":"0.2.0"}')
	env.advance(1000)
	local op = last_op(w)
	assert(op and op.op == "open", "screen page opened")
	assert(string.find(op.url, "^http://127%.0%.0%.1:5000/%x+/screen/"), "page url " .. op.url)
	eq(string.match(op.url, "/screen/(.+)$"), "android%3APixel_8_API_35", "page of the picked device")
	eq(op.how, "beside", "docked beside")

	-- Asked again, a running device's page is focused, not opened twice.
	local opens = #w.win.browser_ops
	env.commands.screen.run(w.win.cx)
	env.advance(10)
	local again = w.win.picks[2]
	local running = item(again, "Pixel 8 API 35")
	eq(running.group, "Running", "running group")
	again.answer.settle(running)
	env.drain()
	eq(#w.win.browser_ops, opens + 1, "only the blocks lookup")
	eq(last_op(w).op, "blocks", "looked up open blocks")
	eq(w.win.focused, w.win.browser_blocks[1].block, "existing page focused")

	-- The page's Power off button: the bridge reports it and the host stops the emulator.
	local child2 = env.spawns[#env.spawns]
	child2.out('{"ev":"shutdown","id":"' .. ID .. '"}')
	env.drain()
	local killed = false
	for _, c in env.calls do
		if c.argv[1] == ADB and table.find(c.argv, "emu") and table.find(c.argv, "kill") then
			killed = true
		end
	end
	assert(killed, "adb emu kill after the page asked")
end

-- ---------------------------------------------------------------- links set to the default browser

do
	local w = setup(true)
	local env = w.env
	w.win.browser_refuses = {
		kind = "unsupported",
		message = "web links open in the default browser here (Settings › General › Links): open the page there",
	}
	env.commands.screen.run(w.win.cx)
	env.advance(10)
	w.win.picks[1].answer.settle(item(w.win.picks[1], "Pixel 8 API 35"))
	env.advance(1000)
	boot(w)
	env.spawns[#env.spawns].out('{"ev":"ready","port":5000,"version":"0.2.0"}')
	env.advance(1000)
	local op = last_op(w)
	assert(op and op.op == "open" and op.how == nil, "reopened as picture-in-picture")
	eq(w.win.browser_ops[#w.win.browser_ops - 1].how, "beside", "docked open tried first")
	eq(#w.win.files_opened, 0, "not handed to the system browser")
	local block = w.win.browser_blocks[1].block
	local dock = w.win.docked[1]
	assert(dock, "picture-in-picture docked")
	eq(dock.pane, block, "the page's block docked")
	eq(dock.target, op.owner, "beside the owner")
	eq(dock.dir, "right", "to the right")
	eq(w.win.focused, block, "page focused")
	for _, t in w.win.toasts do
		assert(t.level ~= "error", "no error toast: " .. t.text)
	end

	-- Any other refusal is still reported.
	w.win.browser_refuses = { kind = "failed", message = "the browser block did not mount" }
	w.win.browser_blocks = {}
	env.commands.screen.run(w.win.cx)
	env.advance(10)
	w.win.picks[2].answer.settle(item(w.win.picks[2], "Pixel 8 API 35"))
	env.drain()
	eq(#w.win.docked, 1, "nothing docked")
	local t = w.win.toasts[#w.win.toasts]
	eq(t.text, "Could not open the device screen", "failure toasted")
end

-- ---------------------------------------------------------------- a boot that died reaches the window

do
	local w = setup(true)
	local env = w.env
	env.commands.screen.run(w.win.cx)
	env.advance(10)
	w.win.picks[1].answer.settle(item(w.win.picks[1], "Pixel 8 API 35"))
	env.advance(1000)
	-- The emulator wrote a fatal line and never came up: no discovery file, adb still says no.
	env.files["/data/logs/" .. AVD .. ".log"] = "INFO    | Android emulator version 36.2.1.0\nERROR   | x86_64 emulation currently requires hardware acceleration!\n"
	env.advance(10000)
	local t = w.win.toasts[#w.win.toasts]
	eq(t.level, "error", "failure toasted")
	eq(t.text, "Could not start Pixel 8 API 35", "failure names the device")
	assert(string.find(t.sub or "", "hardware acceleration", 1, true), "failure carries the emulator's reason: " .. tostring(t.sub))
	eq(#w.win.browser_ops, 0, "nothing opened")
end

-- ---------------------------------------------------------------- no host half

do
	local w = setup(false)
	local env = w.env
	env.commands.screen.run(w.win.cx)
	env.drain()
	eq(#w.win.picks, 0, "nothing to pick from")
	local t = w.win.toasts[#w.win.toasts]
	assert(t and t.level == "error" and t.text == "Emulator not ready", "no host reported")
end

-- ---------------------------------------------------------------- APK dropped on a block

do
	local w = setup(true)
	local env = w.env
	local store = require("../lib/store")
	local apk = HOME .. "/Downloads/app.apk"
	env.files[apk] = "PK"
	local other = env.open_route({ path = HOME .. "/notes.txt", host = "local", how = "default", origin = "drop" }, w.win.cx)
	eq(other, nil, "other drops stay Tern's")
	local decision: any = env.open_route({ path = apk, host = "local", how = "default", origin = "drop" }, w.win.cx)
	eq(decision and decision.handled, true, "an APK drop is handled")
	local edge: any = env.open_route({ path = apk, host = "local", how = "split", origin = "drop" }, w.win.cx)
	eq(edge and edge.handled, true, "an APK drop on the block's edge is handled")
	local linked = env.open_route({ path = apk, host = "local", how = "default", origin = "link" }, w.win.cx)
	eq(linked, nil, "only drops are claimed")
	eq(#w.win.blocks, 1, "the console opens for it")
	env.advance(10)
	eq(store.take_apk_drop(), apk, "the drop reaches the console")
end

print("window ok")
