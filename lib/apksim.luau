--!strict
-- The optional second engine: apksim (https://github.com/aglose/apksim, Apache 2.0) runs an APK
-- in a plain JVM and streams its screen over HTTP, so an app can be looked at without an Android
-- virtual device. It is a peer of the AVD path, not a replacement: the emulator code here is
-- untouched and either engine can be used at any time.
--
-- The server is started detached, like an emulator, so it outlives a Tern reload: this module
-- finds it again through the pid/port it remembers and a health probe. Nothing is ever written
-- inside the plugin directory (a write there reloads every plugin): the token, the app catalog
-- and the logs live in Tern's plugin data directory.
--
-- Two runtimes are supported, in this order: the `apksim` launcher on PATH (a released install),
-- else a container runtime (`docker`, then `podman`) running the pinned image.

local util = require("./util")

local M = {}

export type Backend = "avd" | "apksim"

-- Where apksim serve runs: the release's launcher, or a container runtime and its image.
export type Runtime = {
	kind: "binary" | "container",
	bin: string,
	label: string,
}

-- One APK in the catalog: `id` is apksim's own app id, known once the server listed it.
export type App = { name: string, path: string, id: string? }

export type Status = {
	status: "off" | "starting" | "ready" | "error",
	error: string?,
	runtime: Runtime?,
	port: number?,
	apps: { App },
	sessions: number,
	version: string?,
}

-- The pinned image: the plugin's contract is the protocol of this release, and a new tag is a
-- deliberate change (see docs/serve.md upstream).
local IMAGE = "ghcr.io/aglose/apksim:0.104.0"
local CONTAINER = "tern-avdpad-apksim"
local CONTAINER_PORT = 8080
local START_TIMEOUT_MS = 60 * 1000
local START_POLL_MS = 750
local FETCH_TIMEOUT_MS = 1500
local TOKEN_MIN = 16
-- Maestro flows can drive an app for minutes; one run gets this long.
local FLOW_TIMEOUT_MS = 15 * 60 * 1000

local S = {
	status = "off" :: "off" | "starting" | "ready" | "error",
	error = nil :: string?,
	runtime = nil :: Runtime?,
	detected = false,
	port = nil :: number?,
	version = nil :: string?,
	apps = {} :: { App },
	sessions = 0,
	-- A start/restart is under way (`started_at` is when it began).
	starting = false,
	started_at = 0,
	-- One health/status probe at a time.
	checking = false,
	-- Called after anything here changed.
	notify = nil :: (() -> ())?,
	adopted = false,
	-- The Maestro flow that is running right now, if any: one engine-wide run at a time.
	flow = nil :: { app: string, flow: string }?,
}

local function changed()
	local fn = S.notify
	if fn then
		fn()
	end
end

-- ---------------------------------------------------------------- paths

-- Everything apksim writes for this plugin: token, catalog, logs and its own state folder.
function M.dir(): string
	return tern.plugin.data .. "/apksim"
end

function M.token_path(): string
	return M.dir() .. "/token"
end

function M.catalog_path(): string
	return M.dir() .. "/catalog.txt"
end

local function container_catalog_path(): string
	return M.dir() .. "/catalog-container.txt"
end

function M.log_path(): string
	return M.dir() .. "/logs/serve.log"
end

local function pid_path(): string
	return M.dir() .. "/serve.pid"
end

local function state_dir(): string
	return M.dir() .. "/state"
end

-- ---------------------------------------------------------------- catalog

-- The APKs apksim serves: absolute paths, one per line (apksim's `--apps FILE`).
function M.catalog(): { string }
	local text = util.read(M.catalog_path())
	if text == nil then
		return {}
	end
	local out: { string } = {}
	for _, line in util.lines(text) do
		local p = util.trim(line)
		if p ~= "" and not util.starts(p, "#") then
			table.insert(out, p)
		end
	end
	return out
end

local function write_catalog(paths: { string }): boolean
	util.mkdir(M.dir())
	local ok = util.write(M.catalog_path(), table.concat(paths, "\n") .. if #paths > 0 then "\n" else "")
	return ok
end

-- The apps to show: the catalog's files, matched to apksim's ids by file name.
local function catalog_apps(): { App }
	local out: { App } = {}
	for _, path in M.catalog() do
		table.insert(out, { name = util.basename(path), path = path, id = nil })
	end
	return out
end

local function attach_ids(apps: { App }, listed: { any })
	for _, app in apps do
		local found: any = nil
		for _, remote in listed do
			if type(remote) == "table" and remote.name == app.name then
				found = remote
				break
			end
		end
		if found and type(found.id) == "string" then
			app.id = found.id
		end
	end
end

-- ---------------------------------------------------------------- token

local function new_token(): string
	local seed = table.concat({
		tostring(tern.now()),
		tostring(os.time()),
		tostring(os.clock()),
		tostring(math.random()),
		tostring(math.random()),
		tern.plugin.data,
	}, "|")
	return string.sub(tern.sha256(seed), 1, 32)
end

-- The shared secret every request carries (apksim refuses anything shorter than TOKEN_MIN).
function M.token(): string
	local saved = util.read(M.token_path())
	if saved then
		local t = util.trim(saved)
		if #t >= TOKEN_MIN then
			return t
		end
	end
	local token = new_token()
	util.mkdir(M.dir())
	util.write(M.token_path(), token .. "\n")
	return token
end

-- ---------------------------------------------------------------- runtime

-- The program that starts the server: the release's `apksim`, else a container runtime.
function M.detect(force: boolean?): Runtime?
	if S.detected and not force then
		return S.runtime
	end
	S.detected = true
	local bin = util.which("apksim")
	if bin then
		S.runtime = { kind = "binary", bin = bin, label = "apksim" }
		return S.runtime
	end
	local docker = util.which("docker")
	if docker then
		S.runtime = { kind = "container", bin = docker, label = "Docker" }
		return S.runtime
	end
	local podman = util.which("podman")
	if podman then
		S.runtime = { kind = "container", bin = podman, label = "Podman" }
		return S.runtime
	end
	S.runtime = nil
	return nil
end

function M.status(): Status
	return {
		status = S.status,
		error = S.error,
		runtime = S.runtime or M.detect(),
		port = S.port,
		apps = S.apps,
		sessions = S.sessions,
		version = S.version,
	}
end

function M.set_notify(fn: (() -> ())?)
	S.notify = fn
end

-- ---------------------------------------------------------------- HTTP

local function base(): string?
	if S.port == nil then
		return nil
	end
	return "http://127.0.0.1:" .. tostring(S.port)
end

-- The page that shows one app (or the catalog when `id` is nil), token included: apksim swaps
-- the token for a cookie and takes it out of the address.
function M.url(id: string?): string?
	local b = base()
	if b == nil then
		return nil
	end
	local u = b .. "/?token=" .. M.token()
	if id then
		u ..= "&app=" .. util.url_encode(id)
	end
	return u
end

local function get(path: string, token: string?, cb: (res: FetchResult?) -> ())
	local b = base()
	if b == nil then
		cb(nil)
		return
	end
	local url = b .. path
	local headers: { [string]: string } = {}
	if token then
		headers.Authorization = "Bearer " .. token
	end
	local ok = pcall(function(): any
		tern.fetch(url, { headers = headers, timeout_ms = FETCH_TIMEOUT_MS }, function(r: FetchResult)
			cb(r)
		end)
		return nil
	end)
	if not ok then
		cb(nil)
	end
end

-- ---------------------------------------------------------------- status refresh

local function parse_status(body: string)
	local ok, data = pcall(util.json_decode, body)
	if not ok or type(data) ~= "table" then
		return nil
	end
	return data
end

-- Reads /api/status once the health check passed: version, apps (with their ids) and sessions.
local function read_status()
	get("/api/status", M.token(), function(res)
		S.checking = false
		if res == nil or res.status ~= 200 or type(res.body) ~= "string" then
			S.status = "error"
			S.error = "apksim is not answering its status endpoint"
			changed()
			return
		end
		local data = parse_status(res.body)
		if data == nil then
			S.status = "error"
			S.error = "apksim returned a status this plugin does not understand"
			changed()
			return
		end
		if type(data.apksim) == "string" then
			S.version = data.apksim
		end
		local apps = catalog_apps()
		if type(data.apps) == "table" then
			attach_ids(apps, data.apps)
		end
		S.apps = apps
		S.sessions = if type(data.sessions) == "table" then #data.sessions else 0
		S.status = "ready"
		S.error = nil
		changed()
	end)
end

-- Health probes the server (no token needed), then reads its status.
function M.refresh()
	if S.starting or S.checking or S.status == "off" then
		return
	end
	S.checking = true
	get("/api/health", nil, function(res)
		if res == nil or res.status ~= 200 then
			S.checking = false
			S.status = "error"
			S.error = "apksim is not running"
			changed()
			return
		end
		read_status()
	end)
end

-- After a reload the server started by the previous VM may still run: adopt it when its health
-- answers, so a running engine is not duplicated.
function M.adopt()
	if S.adopted then
		return
	end
	S.adopted = true
	local ok, saved = pcall(tern.kv.get, "apksim")
	if not ok or type(saved) ~= "table" or type(saved.port) ~= "number" then
		return
	end
	S.port = saved.port
	S.starting = true
	S.status = "starting"
	get("/api/health", nil, function(res)
		S.starting = false
		if res ~= nil and res.status == 200 then
			S.status = "ready"
			read_status()
			return
		end
		S.port = nil
		S.status = "off"
		changed()
	end)
end

-- ---------------------------------------------------------------- start and stop

local function remember()
	pcall(tern.kv.set, "apksim", { port = S.port, runtime = if S.runtime then S.runtime.kind else nil })
end

local function forget()
	pcall(tern.kv.set, "apksim", nil)
end

-- The launch line of a detached server: the pid goes to `pid_path` before the launcher execs the
-- JVM, so stop() can end it after a reload.
local function binary_argv(rt: Runtime): { string }
	util.mkdir(util.dirname(M.log_path()))
	util.mkdir(state_dir())
	util.write(M.log_path(), "")
	local log = M.log_path()
	local script = "APKSIM_HOME="
		.. util.shell_quote(state_dir())
		.. ' nohup "$@" >>'
		.. util.shell_quote(log)
		.. " 2>&1 </dev/null & echo $! >"
		.. util.shell_quote(pid_path())
	local argv = { "/bin/sh", "-c", script, "sh", rt.bin, "serve" }
	for _, arg in { "--port", "0", "--bind", "127.0.0.1", "--token", M.token_path(), "--idle", "900" } do
		table.insert(argv, arg)
	end
	if #M.catalog() > 0 then
		for _, arg in { "--apps", M.catalog_path() } do
			table.insert(argv, arg)
		end
	end
	return argv
end

local function container_argv(rt: Runtime): { string }
	local paths = M.catalog()
	local mounts = { M.token_path() .. ":/token:ro", container_catalog_path() .. ":/catalog.txt:ro" }
	local visible: { string } = {}
	for i, path in paths do
		local target = "/apks/" .. tostring(i) .. "/" .. util.basename(path)
		table.insert(mounts, path .. ":" .. target .. ":ro")
		table.insert(visible, target)
	end
	util.write(container_catalog_path(), table.concat(visible, "\n") .. if #visible > 0 then "\n" else "")
	local argv = { rt.bin, "run", "-d", "--name", CONTAINER }
	for _, mount in mounts do
		table.insert(argv, "-v")
		table.insert(argv, mount)
	end
	for _, arg in { "-p", "127.0.0.1::" .. tostring(CONTAINER_PORT), IMAGE, "serve" } do
		table.insert(argv, arg)
	end
	for _, arg in { "--port", tostring(CONTAINER_PORT), "--bind", "0.0.0.0", "--token", "/token", "--idle", "900" } do
		table.insert(argv, arg)
	end
	if #visible > 0 then
		for _, arg in { "--apps", "/catalog.txt" } do
			table.insert(argv, arg)
		end
	end
	return argv
end

-- The port of the server the runtime just started: the container maps one, the launcher prints
-- the one it bound.
local function container_port(rt: Runtime, cb: (port: number?, err: string?) -> ())
	util.run({ rt.bin, "port", CONTAINER, tostring(CONTAINER_PORT) .. "/tcp" }, nil, function(r)
		if r.status ~= 0 then
			cb(nil, util.failure(r, "docker port"))
			return
		end
		local port = tonumber(string.match(r.stdout, ":(%d+)%s*$") or "")
		if port == nil then
			port = tonumber(string.match(r.stdout, ":(%d+)"))
		end
		if port == nil then
			cb(nil, "The container runtime did not report a port")
			return
		end
		cb(port, nil)
	end)
end

-- The `[serve] http://…:PORT/` line the launcher writes once the port is bound.
local function log_port(): number?
	local text = util.read(M.log_path(), 256 * 1024)
	if text == nil then
		return nil
	end
	return tonumber(string.match(text, "%[serve%] http://[^/%s]+:(%d+)/") or "")
end

local function fail(err: string)
	S.starting = false
	S.status = "error"
	S.error = err
	changed()
end

-- Waits for the server to answer its health endpoint; `ready` runs then.
local function await_ready(deadline: number, on_timeout: () -> ())
	tern.timer(START_POLL_MS, function()
		if S.status == "ready" then
			return
		end
		if not S.starting then
			return
		end
		get("/api/health", nil, function(res)
			if res ~= nil and res.status == 200 then
				S.starting = false
				S.status = "ready"
				remember()
				read_status()
				return
			end
			if tern.now() > deadline then
				on_timeout()
				return
			end
			await_ready(deadline, on_timeout)
		end)
	end)
end

-- Starts the server (detached) and waits until it serves. `done` gets an error when it cannot.
function M.start(done: ((err: string?) -> ())?)
	local finish: (err: string?) -> () = done or function(_err: string?) end
	if S.status == "ready" then
		finish(nil)
		return
	end
	local rt = M.detect()
	if rt == nil then
		S.status = "off"
		finish("apksim is not installed and neither Docker nor Podman is on PATH")
		return
	end
	if S.starting then
		finish(nil)
		return
	end
	write_catalog(M.catalog())
	-- The mounts take files: without this Docker creates the token path as a directory.
	M.token()
	util.mkdir(util.dirname(M.log_path()))
	S.starting = true
	S.started_at = tern.now()
	S.status = "starting"
	S.error = nil
	changed()
	local deadline = tern.now() + START_TIMEOUT_MS
	local argv = if rt.kind == "binary" then binary_argv(rt) else container_argv(rt)
	local function started(port: number?, err: string?)
		if port == nil then
			fail(err or "apksim did not report its port")
			finish(S.error)
			return
		end
		S.port = port
		await_ready(deadline, function()
			fail("apksim did not answer within a minute")
			finish(S.error)
		end)
	end
	local function launch()
		util.run(argv, nil, function(r: util.Result)
			if r.status ~= 0 then
				fail(util.failure(r, "starting apksim"))
				finish(S.error)
				return
			end
			if rt.kind == "container" then
				container_port(rt, started)
				return
			end
			local waited = 0
			local function poll()
				local port = log_port()
				if port then
					started(port, nil)
					return
				end
				waited += START_POLL_MS
				if waited > START_TIMEOUT_MS then
					started(nil, "apksim did not report its port")
					return
				end
				tern.timer(START_POLL_MS, poll)
			end
			poll()
		end)
	end
	-- A container left by an earlier failed start holds the fixed name.
	if rt.kind == "container" then
		util.run({ rt.bin, "rm", "-f", CONTAINER }, nil, function(_r)
			launch()
		end)
	else
		launch()
	end
end

-- Restarts the server so it picks up a changed catalog (apksim scans it once at startup).
function M.restart(done: ((err: string?) -> ())?)
	M.stop(function()
		S.status = "off"
		M.start(done)
	end)
end

function M.stop(done: (() -> ())?)
	local finish = done or function() end
	local rt = M.detect()
	if rt == nil or (S.status == "off" and S.port == nil) then
		finish()
		return
	end
	S.starting = false
	S.status = "off"
	S.error = nil
	S.port = nil
	forget()
	changed()
	if rt.kind == "container" then
		util.run({ rt.bin, "rm", "-f", CONTAINER }, nil, function(_r)
			finish()
		end)
		return
	end
	local pid = tonumber(util.trim(util.read(pid_path()) or ""))
	if pid == nil then
		finish()
		return
	end
	util.run({ "/bin/kill", "-TERM", tostring(pid) }, nil, function(_r)
		util.remove(pid_path())
		finish()
	end)
end

-- ---------------------------------------------------------------- maestro flows

-- Flows live in the plugin data dir: one .yaml per flow, run against a catalog app by
-- `apksim maestro APP FLOW` (upstream 0.104). Binary runtime only: the stock container
-- image has neither adb, a Maestro CLI nor grpcio.
function M.flows_dir(): string
	return M.dir() .. "/flows"
end

function M.flows(): { string }
	local out: { string } = {}
	for _, name in util.list(M.flows_dir()) do
		if util.ends(string.lower(name), ".yaml") then
			table.insert(out, M.flows_dir() .. "/" .. name)
		end
	end
	table.sort(out)
	return out
end

function M.flow_run(): { app: string, flow: string }?
	return S.flow
end

-- Runs one flow and answers once, when it has finished.
function M.flow(app_path: string, flow_path: string, done: ((err: string?) -> ())?)
	local finish: (string?) -> () = done or function() end
	if S.flow then
		finish("A flow is already running")
		return
	end
	local rt = M.detect()
	if rt == nil then
		finish("Maestro flows need the apksim binary on PATH; no runtime was found")
		return
	end
	if rt.kind ~= "binary" then
		finish("Maestro flows need the apksim binary; the " .. rt.label .. " container has neither adb nor a Maestro CLI")
		return
	end
	local missing: { string } = {}
	for _, name in { "maestro", "adb" } do
		if util.which(name) == nil then
			table.insert(missing, name)
		end
	end
	if #missing > 0 then
		finish("`apksim maestro` needs " .. table.concat(missing, " and ") .. " on PATH")
		return
	end
	S.flow = { app = app_path, flow = flow_path }
	changed()
	-- A flow may reference files relative to itself (screenshots, configs), so run where it lives.
	util.run({ rt.bin, "maestro", app_path, flow_path }, { cwd = util.dirname(flow_path), timeout_ms = FLOW_TIMEOUT_MS }, function(r)
		S.flow = nil
		changed()
		if r.status ~= 0 then
			finish(util.failure(r, "the flow on " .. util.basename(app_path)))
		else
			finish(nil)
		end
	end)
end

-- ---------------------------------------------------------------- catalog edits

function M.add(path: string): (boolean, string?)
	local full = util.trim(path)
	if not util.ends(string.lower(full), ".apk") then
		return false, "Pick an .apk file"
	end
	if not util.exists(full) then
		return false, "Cannot find " .. util.tilde(full)
	end
	local paths = M.catalog()
	for _, p in paths do
		if p == full then
			return false, "That APK is already in the list"
		end
	end
	table.insert(paths, full)
	if not write_catalog(paths) then
		return false, "Cannot write the catalog in " .. util.tilde(M.dir())
	end
	S.apps = catalog_apps()
	changed()
	return true, nil
end

function M.remove(path: string): boolean
	local paths = M.catalog()
	local keep: { string } = {}
	for _, p in paths do
		if p ~= path then
			table.insert(keep, p)
		end
	end
	if #keep == #paths then
		return false
	end
	write_catalog(keep)
	S.apps = catalog_apps()
	changed()
	return true
end

-- The tail of the server log, for a failure the server does not explain over HTTP.
function M.log(): string?
	local text = util.read(M.log_path(), 256 * 1024)
	if text == nil then
		return nil
	end
	local tail = util.tail(text, 6)
	return if tail == "" then nil else tail
end

return M
