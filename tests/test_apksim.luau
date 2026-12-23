--!strict
-- lib/apksim.luau against a scripted machine: which runtime it picks, the argv for each one, the
-- port it reads back, the token and catalog it keeps in the plugin data directory, the status it
-- reports to the console, and the stop it sends.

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
local DIR = "/data/apksim"
local TOKEN_FILE = DIR .. "/token"
local CATALOG = DIR .. "/catalog.txt"
local CONTAINER_CATALOG = DIR .. "/catalog-container.txt"
local PID_FILE = DIR .. "/serve.pid"
local LOG = DIR .. "/logs/serve.log"
local APKSIM = "/opt/homebrew/bin/apksim"
local DOCKER = "/usr/bin/docker"
local APK = HOME .. "/app/build/outputs/apk/debug/app-debug.apk"

-- What /api/status answers for the pin: sessions as a list, apps with the ids only the server knows.
local STATUS_JSON = table.concat({
	'{"apksim":"0.104.0","max":4,"idleLimitS":900,"maxUploadMb":300,"uptimeS":36,',
	'"warmLaunches":false,"share":false,"rejoinS":15,',
	'"apps":[{"id":"cae61f8f7fa","name":"app-debug.apk","cache":"none"}],',
	'"sessions":[{"id":"s1"}]}',
})

type Handler = (argv: { string }, opts: any) -> any

-- /api/health and /api/status as the server answers them once it is up.
local function up(url: string): any
	if string.find(url, "/api/health", 1, true) then
		return { status = 200, headers = {}, body = "ok", timed_out = false }
	elseif string.find(url, "/api/status", 1, true) then
		return { status = 200, headers = {}, body = STATUS_JSON, timed_out = false }
	end
	return { status = 404, headers = {}, body = "", timed_out = false }
end

local function down(_url: string): any
	return { status = 0, headers = {}, body = "", error = "connection refused", timed_out = false }
end

-- A fake machine with `files` on disk, `vars` in the environment, `handler` answering every
-- process and `fetcher` every request; returns the env and a freshly required module.
local function setup(
	files: { [string]: string }?,
	handler: Handler?,
	fetcher: ((url: string) -> any)?
): (any, any)
	local env = F.new({ env = { HOME = HOME, PATH = "/usr/bin:/bin" } })
	local entries: { [string]: string } = files or {}
	for path, text in entries do
		env.files[path] = text
	end
	if handler then
		env.process = function(argv: { string }, opts: any): any
			return handler(argv, opts)
		end
	end
	if fetcher then
		env.fetch = function(url: string, _opts: any): any
			return fetcher(url)
		end
	end
	harness.fresh(env)
	return env, require("../lib/apksim")
end

local function called(env: any, pred: (argv: { string }) -> boolean): { string }?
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

local function of(argv: { string }, flag: string): any
	local at = table.find(argv, flag)
	if at == nil then
		return nil
	end
	return argv[at + 1]
end

-- ---------------------------------------------------------------- nothing to run

do
	local env, a = setup()
	eq(a.detect(), nil, "no launcher, no container runtime")
	local st = a.status()
	eq(st.status, "off", "off")
	eq(st.runtime, nil, "no runtime reported")

	local err: string? = "unset"
	a.start(function(e: string?)
		err = e
	end)
	env.drain()
	assert(
		err and string.find(err, "neither Docker nor Podman", 1, true),
		"start says what is missing: " .. tostring(err)
	)
	eq(#env.calls, 0, "nothing was run")
	eq(a.url(nil), nil, "no page without a server")
end

-- ---------------------------------------------------------------- Docker: the container path

do
	local env, a = setup({ [DOCKER] = "#!" }, function(argv: { string }): any
		if argv[2] == "run" then
			return ok("9f2c1ad4\n")
		elseif argv[2] == "port" then
			return ok("127.0.0.1:49153\n")
		elseif argv[2] == "rm" then
			return ok()
		end
		return { status = 1, stdout = "", stderr = "unexpected " .. table.concat(argv, " "), timed_out = false }
	end, up)

	local rt = a.detect()
	assert(rt, "docker found")
	eq(rt.kind, "container", "container runtime")
	eq(rt.label, "Docker", "named Docker")

	env.files[APK] = "PK"
	local added, why = a.add(APK)
	eq(added, true, "apk added: " .. tostring(why))
	eq(env.files[CATALOG], APK .. "\n", "catalog written, one path per line")

	a.start(function(_e: string?) end)
	env.drain()
	local run = called(env, function(argv)
		return argv[1] == DOCKER and argv[2] == "run"
	end)
	assert(run, "docker run")
	assert(has(run :: { string }, "-d"), "detached, so it outlives a reload")
	eq(of(run :: { string }, "--name"), "tern-avdpad-apksim", "a fixed name to stop it by")
	assert(has(run :: { string }, TOKEN_FILE .. ":/token:ro"), "token mounted read-only")
	assert(has(run :: { string }, CONTAINER_CATALOG .. ":/catalog.txt:ro"), "catalog mounted read-only")
	assert(has(run :: { string }, APK .. ":/apks/1/app-debug.apk:ro"), "apk mounted read-only")
	eq(env.files[CONTAINER_CATALOG], "/apks/1/app-debug.apk\n", "catalog lists the container's apk path")
	eq(of(run :: { string }, "-p"), "127.0.0.1::8080", "loopback, an ephemeral host port")
	assert(has(run :: { string }, "ghcr.io/aglose/apksim:0.104.0"), "the pinned image")
	eq(of(run :: { string }, "--token"), "/token", "the container's own mount path")
	eq(of(run :: { string }, "--apps"), "/catalog.txt", "the container's catalog path")
	assert(has(run :: { string }, "--bind") and of(run :: { string }, "--bind") == "0.0.0.0", "inside the container")
	eq(#env.fetches, 0, "nothing probed before the port is known")

	env.advance(1000)
	local st = a.status()
	eq(st.status, "ready", "health answered")
	eq(st.port, 49153, "host port from docker port")
	eq(st.version, "0.104.0", "version read from /api/status")
	eq(st.sessions, 1, "one session")
	eq(#st.apps, 1, "the catalog's app")
	eq(st.apps[1].name, "app-debug.apk", "named by its file")
	eq(st.apps[1].id, "cae61f8f7fa", "id from the server")
	assert(
		env.fetches[#env.fetches].url == "http://127.0.0.1:49153/api/status",
		"the status is read over loopback"
	)
	eq(env.fetches[#env.fetches].opts.headers.Authorization, "Bearer " .. a.token(), "status carries the token")

	local url = a.url(st.apps[1].id)
	assert(url and string.find(url, "^http://127%.0%.0%.1:49153/%?token="), "page url " .. tostring(url))
	assert(string.find(url :: string, "&app=cae61f8f7fa", 1, true), "the app is in the url")

	a.stop()
	env.drain()
	assert(called(env, function(argv)
		return argv[1] == DOCKER and argv[2] == "rm" and has(argv, "-f") and has(argv, "tern-avdpad-apksim")
	end), "docker rm -f")
	eq(a.status().status, "off", "off after stop")
	eq(a.url(nil), nil, "no page after stop")
end

-- ---------------------------------------------------------------- the launcher: the binary path

do
	local env, a = setup({ [APKSIM] = "#!", [APK] = "PK" }, function(_argv: { string }): any
		return ok()
	end, up)
	local rt = a.detect()
	assert(rt, "launcher found")
	eq(rt.kind, "binary", "binary runtime")
	eq(rt.label, "apksim", "named apksim")

	a.add(APK)
	a.start(function(_e: string?) end)
	a.start(function(_e: string?) end)
	local runs = 0
	for _, c in env.calls do
		if c.argv[1] == "/bin/sh" then
			runs += 1
		end
	end
	eq(runs, 1, "a second start while starting does not launch twice")

	env.drain()
	local run = called(env, function(argv)
		return argv[1] == "/bin/sh"
	end)
	assert(run, "started through a shell line")
	local script = (run :: { string })[3]
	assert(string.find(script, "APKSIM_HOME=", 1, true), "its state folder is the plugin's")
	assert(string.find(script, "nohup", 1, true), "detached from the plugin VM")
	assert(string.find(script, "$! >", 1, true), "pid written for a later stop")
	eq((run :: { string })[4], "sh", "the shell's own name for $0")
	eq((run :: { string })[5], APKSIM, "the launcher itself")
	eq((run :: { string })[6], "serve", "serve right after the program")
	eq(of(run :: { string }, "--port"), "0", "an ephemeral port")
	eq(of(run :: { string }, "--bind"), "127.0.0.1", "loopback only")
	eq(of(run :: { string }, "--token"), TOKEN_FILE, "the token file")
	eq(of(run :: { string }, "--apps"), CATALOG, "the catalog file")
	eq(#env.fetches, 0, "nothing probed before the log names the port")

	-- The launcher prints its address once the port is bound.
	env.files[LOG] = "[serve] http://127.0.0.1:45678/?token=abc  (1 apps listed, up to 4 sessions)\n"
	env.advance(5000)
	local st = a.status()
	eq(st.status, "ready", "ready once the log has the port")
	eq(st.port, 45678, "port from the log line")

	env.files[PID_FILE] = "4242\n"
	a.stop()
	env.drain()
	local kill = called(env, function(argv)
		return argv[1] == "/bin/kill"
	end)
	assert(kill, "the pid was signalled")
	eq((kill :: { string })[2], "-TERM", "a graceful stop")
	eq((kill :: { string })[3], "4242", "the remembered pid")
	eq(env.files[PID_FILE], nil, "pid file removed")
	eq(a.status().port, nil, "address forgotten")
end

-- ---------------------------------------------------------------- a server that never answers

do
	local env, a = setup({ [DOCKER] = "#!" }, function(argv: { string }): any
		if argv[2] == "port" then
			return ok("127.0.0.1:49154\n")
		end
		return ok()
	end, down)
	local err: string? = "unset"
	a.start(function(e: string?)
		err = e
	end)
	env.advance(70 * 1000)
	eq(a.status().status, "error", "a server that never answers is an error")
	eq(a.status().error, "apksim did not answer within a minute", "the error says what timed out")
	assert(err ~= "unset" and err == a.status().error, "the caller is told")
end

-- ---------------------------------------------------------------- the token and the catalog

do
	local env, a = setup()
	local token = a.token()
	eq(#token, 32, "a 32-character token")
	eq(env.files[TOKEN_FILE], token .. "\n", "persisted for the next VM")
	eq(a.token(), token, "read back unchanged")

	-- apksim refuses anything shorter than 16 characters, so a short file is replaced, not used.
	env.files[TOKEN_FILE] = "short\n"
	local fresh = a.token()
	eq(#fresh, 32, "regenerated at full length")
	eq(env.files[TOKEN_FILE], fresh .. "\n", "the bad one replaced")
end

do
	local env, a = setup({ [APK] = "PK" })
	local other = HOME .. "/other/release.apk"
	env.files[other] = "PK"

	local added, why = a.add("/nowhere/gone.apk")
	eq(added, false, "a missing file is refused")
	eq(why, "Cannot find /nowhere/gone.apk", "the refusal names the path")

	added, why = a.add(HOME .. "/notes.txt")
	eq(added, false, "only .apk files")
	eq(why, "Pick an .apk file", "the refusal says what to pick")

	eq(a.add(APK), true, "first apk")
	eq(a.add(other), true, "second apk")
	local dup, dwhy = a.add(APK)
	eq(dup, false, "the same path twice is refused")
	eq(dwhy, "That APK is already in the list", "the duplicate refusal")
	eq(env.files[CATALOG], APK .. "\n" .. other .. "\n", "both paths, in order")
	eq(#a.status().apps, 2, "both listed before the server runs")

	eq(a.remove(APK), true, "removed")
	eq(env.files[CATALOG], other .. "\n", "the other one stays")
	eq(a.remove("/nowhere/gone.apk"), false, "removing an absent path changes nothing")
end

-- ---------------------------------------------------------------- adopting a running server

do
	local env, a = setup({}, nil, up)
	env.kv.apksim = { port = 49153 }
	a.adopt()
	eq(a.status().status, "starting", "probes the remembered address")
	env.drain()
	eq(a.status().status, "ready", "the server the last VM started")
	eq(a.status().port, 49153, "same port")

	env.kv.apksim = { port = 49153 }
	a.adopt()
	eq(#env.fetches, 2, "adopted once, not on every call")
end

do
	local env, a = setup({}, nil, down)
	env.kv.apksim = { port = 49153 }
	a.adopt()
	env.drain()
	eq(a.status().status, "off", "a dead address is forgotten")
	eq(a.status().port, nil, "no port kept")
end

-- ---------------------------------------------------------------- refresh

do
	local env, a = setup({}, nil, down)
	eq(a.status().status, "off", "never started")
	a.refresh()
	env.drain()
	eq(#env.fetches, 0, "an off server is never probed")
	eq(a.status().status, "off", "still off")
end

do
	local env, a = setup({}, nil, up)
	env.kv.apksim = { port = 49153 }
	a.adopt()
	env.drain()
	eq(a.status().status, "ready", "up")
	env.fetch = function(_url: string, _opts: any): any
		return down(_url)
	end
	a.refresh()
	env.drain()
	eq(a.status().status, "error", "a server that stopped answering is an error")
	eq(a.status().error, "apksim is not running", "and says so")
end

-- ---------------------------------------------------------------- the log tail

do
	local env, a = setup()
	eq(a.log(), nil, "no log, no tail")
	env.files[LOG] = "one\ntwo\nthree\n"
	eq(a.log(), "one\ntwo\nthree", "a short log is shown whole")
	local lines: { string } = {}
	for i = 1, 10 do
		table.insert(lines, "line " .. tostring(i))
	end
	env.files[LOG] = table.concat(lines, "\n") .. "\n"
	eq(a.log(), "line 5\nline 6\nline 7\nline 8\nline 9\nline 10", "the last six lines of a long one")
end

-- ---------------------------------------------------------------- maestro flows

do -- what counts as a flow, and what runs it
	local env, a = setup({
		[DIR .. "/flows/b.yaml"] = "flow",
		[DIR .. "/flows/a.yaml"] = "flow",
		[DIR .. "/flows/note.txt"] = "no",
	})
	local flows = a.flows()
	eq(#flows, 2, "only .yaml files are flows")
	eq(flows[1], DIR .. "/flows/a.yaml", "sorted by name")

	local err: string? = "unset"
	a.flow("/apps/app.apk", DIR .. "/flows/f.yaml", function(e: string?)
		err = e
	end)
	assert(
		err and string.find(err, "no runtime was found", 1, true),
		"without a binary the flow refuses: " .. tostring(err)
	)
	eq(#env.calls, 0, "nothing was run")

	-- The binary is there, the tools it shells out to are not.
	env.files[APKSIM] = "#!"
	a.detect(true)
	err = "unset"
	a.flow("/apps/app.apk", DIR .. "/flows/f.yaml", function(e: string?)
		err = e
	end)
	assert(
		err and string.find(err, "maestro and adb on PATH", 1, true),
		"missing tools are named: " .. tostring(err)
	)

	-- Everything present: one run, the upstream argv, where the flow lives.
	env.files["/usr/bin/maestro"] = "#!"
	env.files["/usr/bin/adb"] = "#!"
	a.flow("/apps/app.apk", DIR .. "/flows/f.yaml", function(_e: string?) end)
	local run = called(env, function(argv)
		return argv[2] == "maestro"
	end)
	assert(run, "apksim maestro ran")
	eq((run :: { string })[3], "/apps/app.apk", "the app's APK")
	eq((run :: { string })[4], DIR .. "/flows/f.yaml", "the flow file")

	-- A second call while one runs is refused.
	err = "unset"
	a.flow("/apps/app.apk", DIR .. "/flows/f.yaml", function(e: string?)
		err = e
	end)
	assert(
		err and string.find(err, "already running", 1, true),
		"one flow at a time: " .. tostring(err)
	)
	env.drain()
	eq(a.flow_run(), nil, "the first run finished")

	-- The run answers once, with the failure's tail when it fails.
	env.process = function(): any
		return { status = 1, stdout = "", stderr = "no devices found", timed_out = false }
	end
	err = "unset"
	a.flow("/apps/app.apk", DIR .. "/flows/f.yaml", function(e: string?)
		err = e
	end)
	assert(a.flow_run() ~= nil, "the run is remembered while it is out")
	env.drain()
	assert(
		err and string.find(err, "no devices found", 1, true),
		"the failure's tail comes back: " .. tostring(err)
	)
	eq(a.flow_run(), nil, "the run is forgotten when it ends")

	-- And a passing run answers with no error.
	env.process = function(): any
		return { status = 0, stdout = "", stderr = "", timed_out = false }
	end
	err = "unset"
	a.flow("/apps/app.apk", DIR .. "/flows/f.yaml", function(e: string?)
		err = e
	end)
	env.drain()
	eq(err, nil, "a passing flow")
end

print("test_apksim ok")
