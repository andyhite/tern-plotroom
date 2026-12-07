--!strict
-- The world every regression case runs in: a fake Tern SDK with a virtual clock (timers and os.time), process
-- runner, kv store, filesystem, JSON, UI builders and block host, plus semantic gh and git models, and the
-- assertions and scenes shared by the case files in tests/cases. The fakes keep state and fail the way the SDK
-- documents (fs and kv raise, spawns raise, timeouts kill), so a case checks outcomes: toasts, kv, files, argv,
-- rendered text. It never touches the network, a real repository or the user's files.

local M = {}

export type Require = (string) -> any
export type Loader = (any, any) -> Require

export type Github = typeof(require("../github"))
export type Jira = typeof(require("../jira"))

-- 2026-10-12T12:00:00Z: where every world's clock starts.
local EPOCH = 1791806400
-- What the window appends to every agent's prompt: the fake agents:start cuts it off and records `report`.
local REPORT_TAIL = "\n\n" .. require("../prompts").REPORT
M.EPOCH = EPOCH

-- ---------------------------------------------------------------- assertions

local NULL: any = setmetatable({}, {
	__tostring = function(): string
		return "null"
	end,
})
M.NULL = NULL
local arrayTags: { [any]: boolean } = (setmetatable({}, { __mode = "k" }) :: any)

-- The SDK tags an array with a protected metatable: table.clone refuses it ("table has a protected metatable").
local function tagArray(list: any): any
	arrayTags[list] = true
	if getmetatable(list) == nil then
		setmetatable(list, { __metatable = "protected" })
	end
	return list
end

local ESCAPES: { [string]: string } = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

local function quote(s: string): string
	local body = string.gsub(s, '[%c"\\]', function(c: string): string
		return ESCAPES[c] or string.format("\\u%04x", string.byte(c))
	end)
	return '"' .. body .. '"'
end

local function isArray(t: any): boolean
	if arrayTags[t] then
		return true
	end
	local n = 0
	for _ in t do
		n += 1
	end
	if n == 0 then
		return false
	end
	for i = 1, n do
		if t[i] == nil then
			return false
		end
	end
	return true
end

local function jsonInto(v: any, out: { string }, depth: number)
	local kind = type(v)
	if v == nil or v == NULL then
		table.insert(out, "null")
	elseif kind == "boolean" then
		table.insert(out, if v then "true" else "false")
	elseif kind == "number" then
		if v ~= v or v == math.huge or v == -math.huge then
			error("json: cannot encode a non-finite number", 0)
		end
		table.insert(out, if v == math.floor(v) and math.abs(v) < 1e15 then string.format("%d", v) else string.format("%.17g", v))
	elseif kind == "string" then
		table.insert(out, quote(v))
	elseif kind == "table" then
		if depth > 64 then
			error("json: nesting is too deep", 0)
		end
		if isArray(v) then
			table.insert(out, "[")
			for i = 1, #v do
				if i > 1 then
					table.insert(out, ",")
				end
				jsonInto(v[i], out, depth + 1)
			end
			table.insert(out, "]")
		else
			local keys: { string } = {}
			for k in v do
				if type(k) ~= "string" then
					error("json: object keys must be strings", 0)
				end
				table.insert(keys, k)
			end
			table.sort(keys)
			table.insert(out, "{")
			for i, k in keys do
				if i > 1 then
					table.insert(out, ",")
				end
				table.insert(out, quote(k))
				table.insert(out, ":")
				jsonInto(v[k], out, depth + 1)
			end
			table.insert(out, "}")
		end
	else
		error("json: cannot encode a " .. kind, 0)
	end
end

-- Compact JSON with sorted keys: tables with keys 1..n (or tagged by json.array) are arrays.
local function jsonEncode(v: any): string
	local out: { string } = {}
	jsonInto(v, out, 0)
	return table.concat(out)
end
M.jsonEncode = jsonEncode

local function jsonDecode(text: string): any
	local pos = 1
	local function where(message: string): string
		return "json: " .. message .. " at byte " .. pos
	end
	local function skip()
		pos = string.find(text, "[^ \t\r\n]", pos) or (#text + 1)
	end
	local parseValue: () -> any
	local function parseString(): string
		local out: { string } = {}
		pos += 1
		while true do
			local stop = string.find(text, '["\\%c]', pos)
			if not stop then
				error(where("unterminated string"), 0)
			end
			table.insert(out, string.sub(text, pos, stop - 1))
			local c = string.sub(text, stop, stop)
			if c == '"' then
				pos = stop + 1
				return table.concat(out)
			elseif c ~= "\\" then
				error(where("control character in string"), 0)
			end
			local e = string.sub(text, stop + 1, stop + 1)
			pos = stop + 2
			if e == "u" then
				local cp = tonumber(string.sub(text, pos, pos + 3), 16)
				if not cp then
					error(where("bad \\u escape"), 0)
				end
				pos += 4
				if cp >= 0xD800 and cp <= 0xDBFF and string.sub(text, pos, pos + 1) == "\\u" then
					local lo = tonumber(string.sub(text, pos + 2, pos + 5), 16)
					if lo and lo >= 0xDC00 and lo <= 0xDFFF then
						cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
						pos += 6
					end
				end
				table.insert(out, utf8.char(cp))
			elseif e == "n" then
				table.insert(out, "\n")
			elseif e == "t" then
				table.insert(out, "\t")
			elseif e == "r" then
				table.insert(out, "\r")
			elseif e == "b" then
				table.insert(out, "\b")
			elseif e == "f" then
				table.insert(out, "\f")
			elseif e == '"' or e == "\\" or e == "/" then
				table.insert(out, e)
			else
				error(where("bad escape"), 0)
			end
		end
	end
	parseValue = function(): any
		skip()
		local c = string.sub(text, pos, pos)
		if c == "{" then
			local obj: { [string]: any } = {}
			pos += 1
			skip()
			if string.sub(text, pos, pos) == "}" then
				pos += 1
				return obj
			end
			while true do
				skip()
				if string.sub(text, pos, pos) ~= '"' then
					error(where("expected a key"), 0)
				end
				local key = parseString()
				skip()
				if string.sub(text, pos, pos) ~= ":" then
					error(where("expected ':'"), 0)
				end
				pos += 1
				local value = parseValue()
				if value ~= NULL then
					obj[key] = value -- null members are dropped, as the SDK does
				end
				skip()
				local sep = string.sub(text, pos, pos)
				pos += 1
				if sep == "}" then
					return obj
				elseif sep ~= "," then
					error(where("expected ',' or '}'"), 0)
				end
			end
		elseif c == "[" then
			local list: { any } = {}
			tagArray(list)
			pos += 1
			skip()
			if string.sub(text, pos, pos) == "]" then
				pos += 1
				return list
			end
			while true do
				table.insert(list, parseValue())
				skip()
				local sep = string.sub(text, pos, pos)
				pos += 1
				if sep == "]" then
					return list
				elseif sep ~= "," then
					error(where("expected ',' or ']'"), 0)
				end
			end
		elseif c == '"' then
			return parseString()
		elseif string.sub(text, pos, pos + 3) == "true" then
			pos += 4
			return true
		elseif string.sub(text, pos, pos + 4) == "false" then
			pos += 5
			return false
		elseif string.sub(text, pos, pos + 3) == "null" then
			pos += 4
			return NULL
		end
		local literal = string.match(text, "^-?[0-9][0-9.eE+-]*", pos)
		local n = if literal then tonumber(literal) else nil
		if not literal or not n then
			error(where("unexpected character"), 0)
		end
		pos += #literal
		return n
	end
	local result = parseValue()
	skip()
	if pos <= #text then
		error(where("trailing characters"), 0)
	end
	return if result == NULL then nil else result
end
M.jsonDecode = jsonDecode

local function show(v: any): string
	if type(v) == "string" then
		return '"' .. v .. '"'
	elseif type(v) == "table" then
		local ok, text = pcall(jsonEncode, v)
		return if ok then text else "<table>"
	end
	return tostring(v)
end
M.show = show

-- Assertions are plain functions over `any` (no assert refinement), blaming the calling line.
local function eq(actual: any, expected: any, what: string)
	if actual ~= expected then
		error(what .. ": expected " .. show(expected) .. ", got " .. show(actual), 2)
	end
end
M.eq = eq

local function same(actual: any, expected: any, what: string)
	local a, b = show(actual), show(expected)
	if a ~= b then
		error(what .. ": expected " .. b .. ", got " .. a, 2)
	end
end
M.same = same

local function yes(cond: any, what: string)
	if not cond then
		error(what, 2)
	end
end
M.yes = yes

local function has(text: any, needle: string, what: string)
	if type(text) ~= "string" or not string.find(text, needle, 1, true) then
		error(what .. ": expected text containing " .. show(needle) .. ", got " .. show(text), 2)
	end
end
M.has = has

local function lacks(text: any, needle: string, what: string)
	if type(text) == "string" and string.find(text, needle, 1, true) then
		error(what .. ": did not expect " .. show(needle) .. " in " .. show(text), 2)
	end
end
M.lacks = lacks

local function keyOf(name: string, mods: string?, text: string?): Key
	local m = mods or ""
	return {
		name = name,
		text = text,
		ctrl = string.find(m, "c", 1, true) ~= nil,
		alt = string.find(m, "a", 1, true) ~= nil,
		shift = string.find(m, "s", 1, true) ~= nil,
		meta = string.find(m, "m", 1, true) ~= nil,
	}
end
M.keyOf = keyOf

-- ---------------------------------------------------------------- the fake SDK

export type Toast = { level: string, text: string, sub: string? }
export type Call = { argv: { string }, cwd: string?, env: { [string]: string }, stdin: string?, timeoutMs: number?, at: number }
export type Reply = {
	status: number?,
	stdout: string?,
	stderr: string?,
	delay: number?,
	timedOut: boolean?,
	raise: string?,
	repeatCallback: boolean?, -- a misbehaving runtime that reports one process twice
}
export type Responder = (Call) -> Reply?
export type PaneRow = { pane: number, cwd: string? }
export type Event = { at: number, seq: number, run: () -> (), live: boolean }
export type WinPane = { block: string?, cwd: string, tab: number, kind: string?, url: string?, title: string?, parked: boolean?, running: { line: string, ms: number }?, last: { line: string, status: number, took_ms: number }? }

-- The window half of the world: sessions, tabs and panes that answer like cx.session/layout/hosts do. A nil from
-- new_tab is the SDK's "no pane" answer; "raise" is a failing call.
export type Win = {
	panes: { [number]: WinPane },
	tabs: { { id: number, session: number, color: string? } },
	sessions: { number },
	focused: number?,
	surfaces: { [number]: any }, -- pane -> { main, dock, layer } regions of TSP nodes
	events: { { pane: number, ev: { [string]: any } } },
	switches: { number },
	current: number, -- the session shown: sessions:switch sets it, and a new tab (a new_tab, a "tab" agent) opens in it
	sessionHosts: { [number]: number }, -- session -> its host (default 1); cx.layout:move and move_to_tab refuse a pane into another host's tab
	closes: { number }, -- every cx.layout:close, which ends the pane (its tab closes with its last pane)
	launches: { { [string]: any } },
	tabNames: { [number]: string },
	browser: { any },
	remoteHost: boolean,
	newTab: string, -- "ok" | "nil" | "raise"
	picks: { any }, -- every cx:pick request
	choose: (string | { string })?, -- the label(s) cx:pick answers with: the first item a pick offers under one of them; nil, or no match, dismisses it
	decide: ((any) -> (string?, boolean?))?, -- answers a pick from its request instead of `choose`: the label to take (nil dismisses) and whether the answer arrives without a window cx
	typed: string?, -- what cx:prompt answers with; nil dismisses it
	agents: { any }, -- every cx.agents:start request
	agentStates: { [number]: string }, -- agent pane -> state cx.agents:list reports (a started agent is "working"; a closed pane is not listed)
	agentCalls: { { op: string, pane: number, text: string? } }, -- every cx.agents interrupt / stop / ask
	askFails: boolean, -- cx.agents:ask raises (the agent cannot take a message now)
	agentNotes: { [number]: { last_message: string?, delivery_error: string? } }, -- agent pane -> what cx.agents:list also reports
	transcripts: { [number]: { any } }, -- agent pane -> its chat, oldest first, as cx.agents:transcript gives it
	prompts: { any }, -- every cx:prompt request
	typedQueue: { string }, -- answers cx:prompt gives first, in order, before `typed`
	hostOf: { [number]: number }, -- pane -> host id (default 1)
	handlers: { [string]: any }, -- tern.on registrations by event name
	runs: { { pane: number, text: string } }, -- every cx:run (text typed into a pane)
	settles: { { pane: number, ms: number? } }, -- every cx.session:settle
	setup: { ms: number?, err: string?, running: boolean?, status: number?, silent: boolean? }, -- what a shell does with a cx:run, as real Tern 0.9.14 reports it: `running` at once, then after `ms` (default 0) `last` with status `status` (default 0); `running` true: it never finishes; `silent`: no shell integration, so neither is ever reported. cx.session:settle resolves only at its deadline (as real Tern does), or with `err` at once
	status: ((any) -> { any }?)?, -- the tern.chrome.status formatter
	tabTitle: ((any) -> string?)?, -- the tern.chrome.tab_title formatter
	windowTitle: ((any) -> string?)?, -- the tern.chrome.window_title formatter
	refreshes: number, -- tern.chrome.refresh calls
	reads: { [number]: number }, -- pane -> cx.session:surface reads
	gitOpened: { string }, -- every path cx.git:open was asked for
	gitFail: string?, -- the error cx.git:open answers with
	selection: any?, -- what cx.session:selection answers with (a BlockSelection; nil: nothing selected)
	selectionAsks: { any }, -- the options of every cx.session:selection call
	fileRead: any?, -- what cx.session:read answers with (a file block's BlockRead)
	filesButtons: { [string]: any }, -- tern.files.button registrations by id
	docs: { [string]: string }, -- path -> the text cx.docs:read answers with (a missing path fails)
	docReads: { string }, -- every path cx.docs:read was asked for
	opensBrowser: boolean, -- cx:open adds a Browser pane (the next id) to tab 1, as Tern does for a page opened beside
	trees: { [number]: any }, -- each tab's split tree as cx.layout:move left it (session:layout prunes and extends it)
}

export type Kv = {
	store: { [string]: string }, -- key -> JSON text, exactly what the SDK would keep on disk
	failGet: { [string]: string }, -- key (or "*") -> the error tern.kv.get raises
	failSet: { [string]: string },
	reads: { [string]: number }, -- key -> how many times the plugin called tern.kv.get on it
	get: (string) -> any, -- decoded value, bypassing failures
	put: (string, any) -> (), -- seeds a value, bypassing failures
}

export type Fs = {
	files: { [string]: string },
	dirs: { [string]: boolean },
	denyMkdir: { [string]: string }, -- path -> the error tern.fs.mkdir raises
	mkdirs: { string }, -- every directory mkdir created, in order
}

export type Block = {
	pane: number,
	cx: any,
	state: () -> any,
	renders: () -> number,
	saved: () -> any,
	render: () -> any,
	view: () -> any, -- the last view rendered, without rendering again
	press: (string, string?, string?) -> boolean?,
	typeText: (string) -> (),
	event: ({ [string]: any }) -> (),
	edit: (string, number, number, string, number?) -> (), -- a native edit: replace UTF-16 units from..to of the editor keyed `key` (as drawn now) with text
	text: () -> string,
	title: () -> string?,
	close: () -> (),
}

export type World = {
	context: string,
	sdk: any,
	load: Require,
	-- A plugin reload: a fresh VM loads module `name` again (fresh module state); the old VM's timers never fire.
	reload: (string) -> any,
	now: () -> number,
	seconds: () -> number,
	advance: (number) -> (),
	flush: () -> (),
	env: { [string]: string? },
	toasts: { Toast },
	opened: { string },
	copied: { string },
	frames: { { pane: number, ops: any } }, -- every cx:frame, oldest first: the ops a block sent its view (a focus move)
	calls: { Call },
	respond: (Responder) -> (),
	strictResponders: () -> (),
	kv: Kv,
	fs: Fs,
	tern: typeof(tern), -- the fake SDK itself, for a case about how the fake behaves
	panes: { PaneRow },
	blocks: { [string]: any },
	lenses: { [string]: any }, -- manifest lens id -> its LensDef, as `tern.lens.define` got it
	open: (number, { string }?, any?) -> Block, -- pane, launch args, saved state: the Plotroom block, `prs`
	openReview: (number, { string }?, any?) -> Block, -- the same for the Draft review block, `review`
	setEncodeViews: (boolean) -> (),
	-- A block opened with no saved state opens on Now, as in Tern, only after setOpensNow(true): otherwise it opens as a
	-- restored one that saved no scope (on its first view), so a case about a view never sees Now's searches.
	setOpensNow: (boolean) -> (),
	-- The local zone of the fake os (see fakeOs): `offset` maps a UTC instant to the zone's offset east of UTC there, in
	-- seconds, so a DST change is an offset that changes at its instant; nil is UTC, the default.
	setZone: (((number) -> number)?) -> (),
	window: Win,
	cx: any, -- the window's cx: what callbacks receive in a window world
	link: (Block) -> (), -- makes `block` the window's pane of the same id: events reach it, its opens are link clicks there, its main region is what the window reads
	click: (string, number?, { alt: boolean? }?) -> any, -- a link click in `pane` (default 1); `{alt = true}` holds Alt
	command: (string, boolean?) -> (),
	commandDef: (string) -> any, -- the def the window passed tern.command for `id`; nil when none
	palette: () -> { string },
	finish: () -> (),
}

local function collectTexts(v: any, out: { string })
	if type(v) == "string" then
		table.insert(out, v)
	elseif type(v) == "table" and v ~= NULL then
		for _, child in v do
			collectTexts(child, out)
		end
	end
end
M.collectTexts = collectTexts

local function parentOf(path: string): string
	local p = string.match(path, "^(.*)/[^/]*$")
	if p == nil or p == "" then
		return "/"
	end
	return p
end

local function cleanPath(path: string): string
	local c = string.gsub(path, "/+$", "")
	return if c == "" then "/" else c
end

-- A view node as the window reads it from a surface: ids are the dotted keys from the region down.
local function tspOf(node: any, id: string): any
	if type(node) ~= "table" then
		return nil
	end
	local out: { [string]: any } = { id = id, p = node.p }
	if type(node.c) == "table" then
		local kids: { any } = {}
		for _, child in node.c do
			local key = if type(child) == "table" and type(child.p) == "table" then child.p.key else nil
			table.insert(kids, tspOf(child, if type(key) == "string" then id .. "." .. key else id))
		end
		out.c = kids
	end
	return out
end

-- `omp models --json` as newWorld answers it: two providers, their models interleaved as no catalog promises not to,
-- and an image model that Settings leaves out (only chat models run agents).
M.OMP_MODELS = '{"models":['
	.. '{"provider":"anthropic","kind":"chat","id":"claude-opus-4-5","selector":"anthropic/claude-opus-4-5","thinking":["low","high"]},'
	.. '{"provider":"openai","kind":"chat","id":"gpt-5.2","selector":"openai/gpt-5.2"},'
	.. '{"provider":"anthropic","kind":"chat","id":"claude-haiku-4-5","selector":"anthropic/claude-haiku-4-5"},'
	.. '{"provider":"openai","kind":"image","id":"gpt-image-1","selector":"openai/gpt-image-1"}'
	.. "]}\n"

-- The host token of the latest world: what `M.tokened` appends, as host/core's `withToken` does.
local linkToken = ""

-- `href` as the host renders it: with its token.
function M.tokened(href: string): string
	return href .. "?k=" .. linkToken
end

local function newWorld(instantiate: Loader, context: string): World
	local nowMs = 0
	local seq = 0
	local queue: { Event } = {}
	local timers: { Event } = {} -- the plugin's own timers, which a reload drops
	local env: { [string]: string? } = {}
	local toasts: { Toast } = {}
	local opened: { string } = {}
	local copied: { string } = {}
	local frames: { { pane: number, ops: any } } = {}
	local calls: { Call } = {}
	-- gh, acli and omp start unless a model of them says otherwise (newGh, newAcli answer first): a block asks gh and acli
	-- for their --version before it lists any view (the Get started checklist asks omp's), and once acli starts, whether
	-- the Jira site has sprints (it has). Settings › Actions asks omp for its models (two providers) and its configured
	-- roles (`slow` and a `review` of its own).
	-- Without a Jira model acli is signed out, so Now's Jira read (every refresh)
	-- fails quietly into Now's problems.
	local responders: { Responder } = {
		function(call: Call): Reply?
			local argv = call.argv
			if (argv[1] == "gh" or argv[1] == "acli" or argv[1] == "omp") and argv[2] == "--version" and #argv == 2 then
				return { stdout = argv[1] .. " version 1.0.0\n" }
			end
			if argv[1] == "git" and argv[2] == "--version" and #argv == 2 then
				return { stdout = "git version 2.43.0\n" }
			end
			if argv[1] == "omp" and argv[2] == "models" and argv[3] == "--json" then
				return { stdout = M.OMP_MODELS }
			end
			if argv[1] == "omp" and argv[2] == "config" and argv[3] == "get" and argv[4] == "modelRoles" then
				return { stdout = '{"key":"modelRoles","value":{"default":"anthropic/claude-opus-4-5","slow":"anthropic/claude-opus-4-5:max","review":"openai/gpt-5.2:high"},"type":"record"}\n' }
			end
			if argv[1] == "acli" and argv[4] == "search" and argv[#argv] == "--count" then
				return { stdout = "✓ Number of work items in the search: 0\n" }
			end
			if argv[1] == "acli" and argv[2] == "jira" and argv[3] == "auth" and argv[4] == "status" then
				return { status = 1, stderr = "✗ Error: unauthorized: use 'acli jira auth login' to authenticate\n" }
			end
			return nil
		end,
	}
	local unmatched: { string } = {}
	local matched: { [number]: boolean } = {}
	local strict = false
	local panes: { PaneRow } = {}
	local blocks: { [string]: any } = {}
	local lenses: { [string]: any } = {}
	local encodeViews = true
	local opensNow = false
	local windowCx: any = nil
	local commands: { [string]: any } = {}
	local routes: { [string]: any } = {}
	local linked: { [number]: Block } = {}

	-- virtual time: events run in (time, creation) order
	local function schedule(delayMs: number, run: () -> ()): Event
		seq += 1
		local ev: Event = { at = nowMs + math.max(0, delayMs), seq = seq, run = run, live = true }
		table.insert(queue, ev)
		return ev
	end

	local function runUntil(limit: number)
		local guard = 0
		while true do
			local best: Event? = nil
			local live: { Event } = {}
			for _, ev in queue do
				if ev.live then
					table.insert(live, ev)
					if ev.at <= limit and (best == nil or ev.at < best.at or (ev.at == best.at and ev.seq < best.seq)) then
						best = ev
					end
				end
			end
			queue = live
			if best == nil then
				return
			end
			best.live = false
			nowMs = math.max(nowMs, best.at)
			best.run()
			guard += 1
			if guard > 100000 then
				error("virtual clock: more than 100000 events before " .. limit .. " ms", 0)
			end
		end
	end

	local function advance(ms: number)
		local limit = nowMs + ms
		runUntil(limit)
		nowMs = math.max(nowMs, limit)
	end

	local win: Win = {
		panes = { [1] = { block = "plotroom.prs", cwd = "/work/r", tab = 1 } },
		tabs = { { id = 1, session = 1 } },
		sessions = { 1 },
		focused = 1,
		surfaces = {},
		events = {},
		switches = {},
		current = 1,
		sessionHosts = {},
		closes = {},
		launches = {},
		tabNames = {},
		browser = {},
		remoteHost = false,
		newTab = "ok",
		picks = {},
		agents = {},
		runs = {},
		settles = {},
		setup = {},
		agentStates = {},
		agentCalls = {},
		askFails = false,
		agentNotes = {},
		transcripts = {},
		prompts = {},
		typedQueue = {},
		hostOf = {},
		handlers = {},
		refreshes = 0,
		reads = {},
		gitOpened = {},
		selection = nil,
		selectionAsks = {},
		fileRead = nil,
		filesButtons = {},
		docs = {},
		docReads = {},
		opensBrowser = false,
		trees = {},
	}
	local nextId = 10

	local function addPane(launch: any, tab: number?): number
		nextId += 1
		local tabId = tab or nextId
		win.panes[nextId] = { block = if launch then launch.block else nil, cwd = if launch and launch.cwd then launch.cwd else "", tab = tabId }
		if not tab then
			table.insert(win.tabs, { id = tabId, session = win.current })
		end
		table.insert(win.launches, launch or {})
		return nextId
	end

	-- The host of tab `tab`'s session (a tab no row names, as a pane's while it moves, is on host 1).
	local function hostOfTab(tab: number): number
		for _, t in win.tabs do
			if t.id == tab then
				return win.sessionHosts[t.session] or 1
			end
		end
		return 1
	end

	-- Tab `tab`'s split tree: as cx.layout:move left it, less the panes no longer tiled in the tab, with the panes new to
	-- it (lowest id first) split off the root's right half, as a pane that opened beside the rest.
	local function treeOf(tab: number): any
		local seen: { [number]: boolean } = {}
		local function prune(t: any): any
			if t == nil then
				return nil
			elseif t.pane then
				local p = win.panes[t.pane]
				if p and p.tab == tab and not p.parked and not seen[t.pane] then
					seen[t.pane] = true
					return t
				end
				return nil
			end
			local a, b = prune(t[1]), prune(t[2])
			if a and b then
				return { split = t.split, ratio = t.ratio, a, b }
			end
			return a or b
		end
		local root = prune(win.trees[tab])
		local fresh: { number } = {}
		for id, p in win.panes do
			if p.tab == tab and not p.parked and not seen[id] then
				table.insert(fresh, id)
			end
		end
		table.sort(fresh)
		for _, id in fresh do
			root = if root then { split = "right", ratio = 0.5, root, { pane = id } } else { pane = id }
		end
		win.trees[tab] = root
		return root
	end

	windowCx = {
		git = {
			open = function(_self: any, path: string): any
				table.insert(win.gitOpened, path)
				return {
					next = function(_self2: any, fn: (any, any, any) -> ())
						schedule(0, function()
							fn(if win.gitFail then nil else 1, win.gitFail, windowCx)
						end)
					end,
				}
			end,
		},
		toast = function(_self: any, level: string, text: string, sub: string?)
			table.insert(toasts, { level = level, text = text, sub = sub })
		end,
		run = function(_self: any, pane: number, text: string)
			table.insert(win.runs, { pane = pane, text = text })
			local p = win.panes[pane]
			if p == nil or win.setup.silent then
				return
			end
			local line = string.gsub(text, "\r$", "")
			schedule(0, function()
				p.running = { line = line, ms = 0 }
			end)
			if not win.setup.running then
				schedule(win.setup.ms or 0, function()
					p.running, p.last = nil, { line = line, status = win.setup.status or 0, took_ms = win.setup.ms or 0 }
				end)
			end
		end,
		-- A block of `kind`, as cx:new_block opens it: beside or default (`how` nil) with `opts.target` in that pane's tab;
		-- any other split, or a glimpse, in the focused pane's tab (Tern ignores `target` there); else a new tab. Unless
		-- `opts.focus` is false, a split takes focus (a glimpse does not). Its launch records the kind, args, how and opts
		-- (`newBlock` true).
		new_block = function(_self: any, kind: string, args: any, how: string?, opts: any): number?
			local targeted = opts and opts.target and (how == nil or how == "beside" or how == "default")
			local target = if targeted then win.panes[opts.target] elseif how ~= "tab" and win.focused then win.panes[win.focused] else nil
			local pane = addPane({ block = kind, cwd = "", newBlock = true, kind = kind, args = args, how = how, opts = opts }, if target then target.tab else nil)
			if how ~= "glimpse" and not (opts and opts.focus == false) then
				win.focused = pane
			end
			return pane
		end,
		session = {
			pane = function(_self: any, id: number): any
				local p = win.panes[id]
				if p == nil then
					return nil
				end
				return { pane = id, block = p.block, cwd = p.cwd, kind = p.kind, url = p.url, title = p.title or "", running = p.running, last = p.last }
			end,
			surface = function(_self: any, id: number, opts: any): any
				-- The need-you poll (every Plotroom pane, on its own timer) is counted apart from the protocol check's reads.
				if not (type(opts) == "table" and opts.root == "main.need") then
					win.reads[id] = (win.reads[id] or 0) + 1
				end
				local s = win.surfaces[id]
				local b = linked[id]
				if b == nil then
					return s
				end
				local v: any = b.view()
				return { main = tspOf(if v then v.main else nil, "main"), layer = if s then s.layer else nil }
			end,
			tab_of = function(_self: any, id: number): number?
				local p = win.panes[id]
				return if p then p.tab else nil
			end,
			settle = function(_self: any, id: number, ms: number?): any
				table.insert(win.settles, { pane = id, ms = ms })
				return {
					next = function(_self2: any, fn: (any, any, any) -> ())
						schedule(if win.setup.err then 0 else ms or 30000, function()
							if win.setup.err or not win.panes[id] then
								return fn(nil, win.setup.err or "pane closed", windowCx)
							end
							fn("", nil, windowCx)
						end)
					end,
				}
			end,
			layout = function(_self: any, tab: number): any
				local root = treeOf(tab)
				return if root then { tab = tab, root = root, floats = {}, zoomed = false, focus = win.focused } else nil
			end,
			tabs = function(_self: any): any
				local rows: { any } = {}
				for _, t in win.tabs do
					table.insert(rows, { id = t.id, session = t.session, color = t.color })
				end
				return rows
			end,
			sessions = function(_self: any): any
				local rows: { any } = {}
				for _, id in win.sessions do
					table.insert(rows, { id = id })
				end
				return rows
			end,
			focused = function(_self: any): number?
				return win.focused
			end,
			panes = function(_self: any): any
				local rows: { any } = {}
				for id, p in win.panes do
					table.insert(rows, { pane = id, cwd = p.cwd, tab = p.tab, kind = p.kind, url = p.url, title = p.title, parked = p.parked })
				end
				return rows
			end,
			selection = function(_self: any, pane: any, opts: any): any
				table.insert(win.selectionAsks, opts)
				local sel: any = win.selection
				if pane ~= nil and sel ~= nil and sel.pane ~= pane then
					return nil -- as the SDK: a pane asked for by id gives that block's own selection only
				end
				return sel
			end,
			read = function(_self: any, _pane: any, _opts: any): any
				return win.fileRead
			end,
			event = function(_self: any, id: number, ev: { [string]: any })
				table.insert(win.events, { pane = id, ev = ev })
				if linked[id] then
					schedule(0, function()
						local b = linked[id]
						if b then
							b.event(ev)
						end
					end)
				end
			end,
		},
		sessions = {
			current = function(_self: any): any
				return { id = win.current or 1 }
			end,
			switch = function(_self: any, id: number)
				table.insert(win.switches, id)
				win.current = id
			end,
		},
		layout = {
			new_tab = function(_self: any, launch: any, _reveal: any): number?
				if win.newTab == "raise" then
					error("layout: the window is closing", 0)
				elseif win.newTab == "nil" then
					return nil
				end
				return addPane(launch, nil)
			end,
			name_tab = function(_self: any, tab: number, name: string)
				win.tabNames[tab] = name
			end,
			color_tab = function(_self: any, tab: number, color: string?)
				for _, t in win.tabs do
					if t.id == tab then
						t.color = color
					end
				end
			end,
			focus = function(_self: any, pane: number)
				win.focused = pane
			end,
			split = function(_self: any, source: number, _dir: string, launch: any): number?
				local from = win.panes[source]
				if from == nil or win.newTab == "nil" then
					return nil
				end
				return addPane(launch, from.tab)
			end,
			dock = function(_self: any, _pane: number, _target: number, _dir: string, _opts: any): any
				return true
			end,
			move_to_tab = function(_self: any, pane: number, tab: number): (boolean, string?)
				local p = win.panes[pane]
				if p and hostOfTab(p.tab) ~= hostOfTab(tab) then
					return false, "another host"
				elseif p then
					p.tab = tab
				end
				return p ~= nil, nil
			end,
			close = function(_self: any, pane: number)
				table.insert(win.closes, pane)
				win.panes[pane] = nil
			end,
			-- Beside target: target's leaf is halved, `pane` taking the half on side `dir`.
			move = function(_self: any, pane: number, target: number, dir: string): boolean
				local p, to = win.panes[pane], win.panes[target]
				if p == nil or to == nil or pane == target or hostOfTab(p.tab) ~= hostOfTab(to.tab) then
					return false
				end
				local from = p.tab
				p.tab = -1 -- out of every tree while it moves
				treeOf(from)
				local function put(t: any): any
					if t.pane == target and dir ~= "swap" then
						local leaf, first = { pane = pane }, dir == "left" or dir == "up"
						return { split = if dir == "right" or dir == "left" then "right" else "down", ratio = 0.5, if first then leaf else t, if first then t else leaf }
					elseif t.pane then
						return t
					end
					return { split = t.split, ratio = t.ratio, put(t[1]), put(t[2]) }
				end
				local root = treeOf(to.tab)
				win.trees[to.tab] = if root then put(root) else nil
				p.tab = to.tab
				return true
			end,
		},
		hosts = {
			list = function(_self: any): any
				local groups: { [number]: { number } } = {}
				for id in win.panes do
					local hostId = win.hostOf[id] or 1
					groups[hostId] = groups[hostId] or {}
					table.insert(groups[hostId], id)
				end
				local rows: { any } = {}
				for hostId, ids in groups do
					table.insert(rows, { id = hostId, name = "host" .. hostId, kind = if win.remoteHost or hostId ~= 1 then "remote" else "local", address = if hostId ~= 1 then "host" .. hostId else nil, panes = ids })
				end
				return rows
			end,
		},
		open = function(_self: any, target: string, how: string?)
			table.insert(win.browser, { url = target, how = how, beside = win.focused })
			if win.opensBrowser then
				nextId += 1
				win.panes[nextId] = { block = nil, cwd = "", tab = 1, kind = "browser", url = target }
			end
		end,
		pick = function(_self: any, opts: any): any
			table.insert(win.picks, opts)
			return {
				next = function(_self2: any, fn: (any, any, any) -> ())
					schedule(0, function()
						local chosen: any = nil
						local want: any = win.choose
						local bare: boolean? = nil
						local decide = win.decide
						if decide then
							want, bare = decide(opts)
						end
						for _, item in opts.items do
							local label: any = item.label
							local hit = false
							if type(want) == "table" then
								hit = table.find(want, label) ~= nil
							else
								hit = label == want
							end
							if hit then
								chosen = item
								break
							end
						end
						fn(chosen, nil, if bare then nil else windowCx)
					end)
				end,
			}
		end,
		prompt = function(_self: any, opts: any): any
			table.insert(win.prompts, opts)
			local answer: string? = if #win.typedQueue > 0 then table.remove(win.typedQueue, 1) else win.typed
			return {
				next = function(_self2: any, fn: (any, any, any) -> ())
					schedule(0, function()
						fn(answer, nil, windowCx)
					end)
				end,
			}
		end,
		copy = function(_self: any, text: string)
			table.insert(copied, text)
		end,
		agents = {
			-- The fixed end-of-run contract is cut off the prompt a case reads, and `report` says it was there, last.
			start = function(_self: any, opts: any): number
				local p: any = opts.prompt
				opts.report = type(p) == "string" and #p > #REPORT_TAIL and string.sub(p, -#REPORT_TAIL) == REPORT_TAIL
				if opts.report then
					opts.prompt = string.sub(p, 1, #p - #REPORT_TAIL)
				end
				table.insert(win.agents, opts)
				-- how = "split" opens it beside the focused pane, in its tab; otherwise in a tab of its own.
				local beside = if opts.how == "split" and win.focused and win.panes[win.focused] then win.panes[win.focused].tab else nil
				local pane = addPane({ cwd = opts.cwd }, beside)
				win.agentStates[pane] = "working"
				win.focused = pane -- as Tern: a started agent is shown
				return pane
			end,
			list = function(_self: any): any
				local rows: { any } = {}
				for pane, state in win.agentStates do
					if win.panes[pane] then
						local note: { last_message: string?, delivery_error: string? } = win.agentNotes[pane] or {}
						table.insert(rows, { pane = pane, state = state, cwd = win.panes[pane].cwd, last_message = note.last_message, delivery_error = note.delivery_error })
					end
				end
				return rows
			end,
			transcript = function(_self: any, pane: number, opts: any): any
				local all = win.transcripts[pane] or {}
				local n = if opts and type(opts.last) == "number" then opts.last else 50
				local out: { any } = {}
				for i = math.max(1, #all - n + 1), #all do
					table.insert(out, all[i])
				end
				return out
			end,
			interrupt = function(_self: any, pane: number)
				table.insert(win.agentCalls, { op = "interrupt", pane = pane })
			end,
			stop = function(_self: any, pane: number)
				table.insert(win.agentCalls, { op = "stop", pane = pane })
			end,
			ask = function(_self: any, pane: number, text: string)
				if win.askFails then
					error("busy", 0)
				end
				table.insert(win.agentCalls, { op = "ask", pane = pane, text = text })
			end,
			get = function(_self: any, agent: number): any
				if win.agentStates[agent] == nil then
					error("no agent in pane " .. agent, 0)
				end
				return {
					pane = agent,
				}
			end,
		},
		docs = {
			read = function(_self: any, path: string): any
				table.insert(win.docReads, path)
				return {
					next = function(_self2: any, fn: (any, any, any) -> ())
						schedule(0, function()
							local text = win.docs[path]
							fn(text, if text == nil then "no such file" else nil, windowCx)
						end)
					end,
				}
			end,
		},
	}

	-- The fake os reproduces what Tern's Luau does with time, in a zone the case picks (`setZone`, else UTC):
	-- * os.time() is the virtual clock in whole seconds (EPOCH + w.now() // 1000).
	-- * os.time(table) reads the table as local time (mktime; Tern measured in America/Chicago reads 1970-01-01 00:00
	--   as 21600), unlike the stock luau CLI the suite runs on, whose os.time(table) is timegm (UTC). It fills a missing
	--   hour with 12 and carries a day or month past its end; `isdst` is ignored, and a wall time a DST change skips or
	--   repeats takes the offset found two steps in (the offset at the time read as UTC, then at that guess).
	-- * os.date(fmt, t) formats instant t (default: the virtual now) in the local zone; a "!" prefix formats it in UTC.
	--   "*t" fields are local, `isdst` is always false, and %z/%Z do not name the zone.
	local zone: ((number) -> number)? = nil
	local fakeOs: any = {
		time = function(t: any?): number
			if t ~= nil then
				-- days from civil, with the overflow of a day or month carried; then from local wall time to the instant
				local d: any = t
				local y: number, m: number = d.year, d.month
				y += (m - 1) // 12
				m = (m - 1) % 12 + 1
				local doy = (153 * (m + (if m > 2 then -3 else 9)) + 2) // 5 + d.day - 1
				if m <= 2 then
					y -= 1
				end
				local era = y // 400
				local yoe = y - era * 400
				local days = era * 146097 + yoe * 365 + yoe // 4 - yoe // 100 + doy - 719468
				local wall = days * 86400 + (d.hour or 12) * 3600 + (d.min or 0) * 60 + (d.sec or 0)
				if zone == nil then
					return wall
				end
				return wall - zone(wall - zone(wall))
			end
			return EPOCH + nowMs // 1000
		end,
		date = function(fmt: string, t: number?): any
			local at = t or EPOCH + nowMs // 1000
			if string.sub(fmt, 1, 1) == "!" then
				return os.date(fmt, at)
			end
			return os.date("!" .. fmt, at + (if zone then zone(at) else 0))
		end,
		clock = os.clock,
		difftime = os.difftime,
	}

	-- kv: values round-trip through JSON like the on-disk store; read/write failures raise
	local kvStore: { [string]: string } = {}
	local kvFailGet: { [string]: string } = {}
	local kvFailSet: { [string]: string } = {}
	local kvReads: { [string]: number } = {}
	local kv: Kv = {
		store = kvStore,
		failGet = kvFailGet,
		failSet = kvFailSet,
		reads = kvReads,
		get = function(key: string): any
			local text = kvStore[key]
			return if text == nil then nil else jsonDecode(text)
		end,
		put = function(key: string, value: any)
			kvStore[key] = jsonEncode(value)
		end,
	}

	-- fs: absolute paths only; failures raise. Plotroom's omp extension and its fork overlay are installed
	-- (tern.plugin.dir below); a case about one missing removes it before the host loads.
	local files: { [string]: string } = { ["/plugins/plotroom/omp/plotroom.ts"] = "// Plotroom's omp extension\n", ["/plugins/plotroom/omp/fork.yml"] = "mcp:\n  enableProjectConfig: false\n" }
	local dirs: { [string]: boolean } = { ["/"] = true }
	local denyMkdir: { [string]: string } = {}
	local mkdirs: { string } = {}
	local fs: Fs = { files = files, dirs = dirs, denyMkdir = denyMkdir, mkdirs = mkdirs }

	local function describe(call: Call): string
		return table.concat(call.argv, " ")
	end

	-- A member of the pinned SDK this fake does not model: it fails loudly instead of silently existing.
	local function unfaked(name: string): (...any) -> ...any
		return function()
			error("the fake tern has no " .. name .. ": add it to the harness before a case needs it", 2)
		end
	end

	local sdk: typeof(tern) = {
		context = context :: any,
		plugin = { id = "plotroom", name = "Tern Plotroom", version = "0.1.0", dir = "/plugins/plotroom", data = "/data/plotroom" },
		runtime = { os = "macos", jit = false },
		log = {
			debug = function() end,
			info = function() end,
			warn = function() end,
			error = function() end,
		},
		json = {
			encode = function(value: any, _pretty: boolean?): string
				return jsonEncode(value)
			end,
			decode = function(text: string): any
				local value = jsonDecode(text)
				return value
			end,
			array = function(t: any?): any
				local list = t or {}
				return tagArray(list)
			end :: any,
			null = NULL,
		},
		now = function(): number
			return nowMs
		end,
		getenv = function(name: string): string?
			return env[name]
		end,
		timer = function(ms: number, fn: (any) -> ()): any
			local ev = schedule(ms, function()
				fn(if context == "window" then windowCx else nil)
			end)
			table.insert(timers, ev)
			return {
				cancel = function(_self: any)
					ev.live = false
				end,
			}
		end,
		kv = {
			get = function(key: string): any
				local why = kvFailGet[key] or kvFailGet["*"]
				if why then
					error(why, 0)
				end
				kvReads[key] = (kvReads[key] or 0) + 1
				return kv.get(key)
			end,
			set = function(key: string, value: any)
				local why = kvFailSet[key] or kvFailSet["*"]
				if why then
					error(why, 0)
				end
				if value == nil then
					kvStore[key] = nil
				else
					kvStore[key] = jsonEncode(value)
				end
			end,
		},
		fs = {
			exists = function(path: string): boolean
				local p = cleanPath(path)
				return files[p] ~= nil or dirs[p] == true
			end,
			mkdir = function(path: string)
				local p = cleanPath(path)
				local why = denyMkdir[p]
				if why then
					error(why, 0)
				end
				if files[p] ~= nil then
					error("mkdir " .. p .. ": File exists", 0)
				end
				local chain: { string } = {}
				local cur = p
				while cur ~= "/" and not dirs[cur] do
					table.insert(chain, 1, cur)
					cur = parentOf(cur)
				end
				for _, d in chain do
					if files[d] ~= nil then
						error("mkdir " .. d .. ": Not a directory", 0)
					end
					dirs[d] = true
				end
				table.insert(mkdirs, p)
			end,
			read = function(path: string, maxBytes: number?): string
				local p = cleanPath(path)
				local text = files[p]
				if text == nil then
					error("read " .. p .. ": No such file or directory", 0)
				end
				if maxBytes and #text > maxBytes then
					error("read " .. p .. ": file is larger than " .. maxBytes .. " bytes", 0) -- the SDK rejects oversize input unread
				end
				return text
			end,
			write = function(path: string, text: string)
				local p = cleanPath(path)
				if not dirs[parentOf(p)] then
					error("write " .. p .. ": No such file or directory", 0)
				end
				files[p] = text
			end,
			list = function(path: string): { string }
				local p = cleanPath(path)
				if files[p] ~= nil then
					error("read_dir " .. p .. ": Not a directory", 0)
				elseif not dirs[p] then
					error("read_dir " .. p .. ": No such file or directory", 0)
				end
				local names: { string } = {}
				for name in files do
					if parentOf(name) == p then
						table.insert(names, string.match(name, "[^/]+$") or name)
					end
				end
				for name in dirs do
					if name ~= "/" and parentOf(name) == p then
						table.insert(names, string.match(name, "[^/]+$") or name)
					end
				end
				table.sort(names)
				return names
			end,
			remove = function(path: string)
				local p = cleanPath(path)
				if files[p] == nil and not dirs[p] then
					error("remove " .. p .. ": No such file or directory", 0)
				end
				files[p] = nil
				dirs[p] = nil
				local prefix = p .. "/"
				for name in files do
					if string.sub(name, 1, #prefix) == prefix then
						files[name] = nil
					end
				end
				for name in dirs do
					if string.sub(name, 1, #prefix) == prefix then
						dirs[name] = nil
					end
				end
			end,
		},
		process = {
			run = function(argv: any, a: any, b: any): any
				local opts: any = a
				local cb: any = b
				if type(a) == "function" then
					opts, cb = nil, a
				end
				-- Like the SDK: bad arguments raise, and a call without a callback returns an Awaitable.
				if type(argv) ~= "table" or #argv == 0 then
					error("tern.process.run: argv must be a non-empty array of strings", 2)
				end
				if opts ~= nil and type(opts) ~= "table" then
					error("tern.process.run: opts must be a table", 2)
				end
				if cb ~= nil and type(cb) ~= "function" then
					error("tern.process.run: the callback must be a function", 2)
				end
				for key in opts or {} do
					if key ~= "cwd" and key ~= "env" and key ~= "stdin" and key ~= "timeout_ms" then
						error("tern.process.run: unknown option " .. tostring(key) .. " (the options are cwd, env, stdin, timeout_ms)", 2)
					end
				end
				local list: { string } = {}
				for i, arg in argv do
					if type(arg) ~= "string" then
						error("tern.process.run: argv[" .. i .. "] is a " .. type(arg) .. ", not a string", 2)
					end
					table.insert(list, arg)
				end
				local awaitable = cb == nil
				local waiter: any = nil
				local settled: any = nil
				if awaitable then
					cb = function(result: any, cx: any)
						settled = result
						if waiter then
							waiter(result, nil, cx)
						end
					end
				end
				local copy: { [string]: string } = {}
				if opts and type(opts.env) == "table" then
					for k, v in opts.env do
						copy[k] = v
					end
				end
				local call: Call = {
					argv = list,
					cwd = if opts then opts.cwd else nil,
					env = copy,
					stdin = if opts then opts.stdin else nil,
					timeoutMs = if opts then opts.timeout_ms else nil,
					at = nowMs,
				}
				table.insert(calls, call)
				local reply: Reply? = nil
				for i = #responders, 1, -1 do
					reply = responders[i](call)
					if reply then
						matched[i] = true
						break
					end
				end
				if not reply then
					table.insert(unmatched, describe(call))
					error("spawn " .. list[1] .. ": no such file or directory (the fake has no responder for this call)", 0)
				end
				if reply.raise then
					error(reply.raise, 0)
				end
				local delay = reply.delay or 0
				local result = {
					status = reply.status or 0,
					stdout = reply.stdout or "",
					stderr = reply.stderr or "",
					timed_out = reply.timedOut == true,
				}
				local limit = call.timeoutMs
				if limit and delay > limit then
					result = { status = -1, stdout = "", stderr = "", timed_out = true }
					delay = limit
				end
				local times = if reply.repeatCallback then 2 else 1
				for _ = 1, times do
					schedule(delay, function()
						cb(result, if context == "window" then windowCx else nil)
					end)
				end
				if awaitable then
					return {
						kind = "process",
						id = #calls,
						next = function(_self: any, fn: any)
							waiter = fn
							if settled then
								fn(settled, nil, if context == "window" then windowCx else nil)
							end
						end,
					}
				end
				return nil
			end :: any,
		},
		ui = (({
			diff = function(text: string, path: string?): any
				return { k = "diff", p = { text = text, path = path } }
			end,
			span = function(t: string, s: string?): any
				return { t = t, s = s }
			end,
			link = function(t: string, href: string, s: string?): any
				return { t = t, s = s, href = href }
			end,
			text = function(spans: any): any
				return { k = "text", p = { spans = spans } }
			end,
			col = function(children: any): any
				return { k = "col", c = children }
			end,
			node = function(kind: string, props: any?, children: any?): any
				return { k = kind, p = props, c = children }
			end,
			-- As Tern's builder outputs it (docs: UI Builders › table): each row's cells keyed by column id, a cell list's row
			-- id "r<i-1>", a TableRow keeping its id, disabled, menu and title.
			table = function(cols: { any }, rows: { any }, opts: any?): any
				local out: { any } = {}
				for i, row in rows do
					local list = if row.cells then row.cells else row
					local cells: { [string]: any } = {}
					for j, col in cols do
						cells[col.id] = list[j]
					end
					table.insert(out, { id = row.id or ("r" .. (i - 1)), cells = cells, disabled = row.disabled, menu = row.menu, title = row.title })
				end
				local p: { [string]: any } = { cols = cols, rows = out }
				for k, v in opts or {} do
					p[k] = v
				end
				return { k = "table", p = p }
			end,
			-- As Tern builds it: a `button` node whose props carry the label as `text`.
			button = function(text: string?, props: any?): any
				local p: { [string]: any } = {}
				for k, v in props or {} do
					p[k] = v
				end
				p.text = text or ""
				return { k = "button", p = p }
			end,
			el = function(tag: string, props: any?, children: any?): any
				local p: { [string]: any } = { tag = tag }
				for k, v in props or {} do
					p[k] = v
				end
				return { k = "el", p = p, c = children }
			end,
		}) :: any),
		pane = {
			list = function(): { PaneRow }
				local rows: { PaneRow } = {}
				for _, row in panes do
					table.insert(rows, { pane = row.pane, cwd = row.cwd })
				end
				return rows
			end :: any, -- ponytail: rows carry only pane and cwd, not PaneInfo's other 17 fields; fill them in when a case reads one
			write = unfaked("pane.write"),
		},
		block = {
			define = function(id: string, def: any)
				if id ~= "prs" and id ~= "review" then
					error("tern.block.define block \"" .. id .. "\" is not declared in plugin.toml: the plugin declares the blocks prs and review", 0)
				end
				blocks[id] = def
			end,
		},
		lens = {
			define = function(id: string, def: any)
				lenses[id] = def
			end,
		},
		files = {
			button = function(def: any)
				win.filesButtons[def.id] = def
			end,
		},
		chrome = {
			status = function(fn: any)
				win.status = fn
			end,
			tab_title = function(fn: any)
				win.tabTitle = fn
			end,
			refresh = function()
				win.refreshes += 1
			end,
			window_title = function(fn: any)
				win.windowTitle = fn
			end,
			program_icon = unfaked("chrome.program_icon"),
		},
		command = function(def: any)
			commands[def.id] = def
		end,
		on = function(name: string, fn: any)
			win.handlers[name] = fn -- lifecycle events fire only when a case calls win.handlers[name]
		end,
		route = {
			link = function(fn: any)
				routes.link = fn
			end,
			open = function(fn: any)
				routes.open = fn
			end,
		},
		-- Declared by the SDK, not used by Plotroom: calling one fails loudly until a case needs it faked.
		carly = {
			export = unfaked("carly.export"),
			context = unfaked("carly.context"),
			schedule = unfaked("carly.schedule"),
			tasks = unfaked("carly.tasks"),
			cancel = unfaked("carly.cancel"),
			on_canvas = unfaked("carly.on_canvas"),
		},
		base64 = { encode = unfaked("base64.encode"), decode = unfaked("base64.decode") },
		sleep = unfaked("sleep"),
		secrets = { get = unfaked("secrets.get"), set = unfaked("secrets.set") },
		fetch = unfaked("fetch") :: any,
		parse = {
			columns = unfaked("parse.columns"),
			packed = unfaked("parse.packed"),
			json_tree = unfaked("parse.json_tree"),
			location = unfaked("parse.location"),
			size = unfaked("parse.size"),
		},
		bind = unfaked("bind"),
		override = unfaked("override"),
		css = unfaked("css"),
	}

	local load = instantiate(sdk, fakeOs)
	linkToken = (load("host/core") :: any).TOKEN -- this world's host token: the links its blocks render carry it

	local function openKind(kind: string, pane: number, args: { string }?, savedState: any?): Block
		local def: any = blocks[kind]
		if def == nil then
			error("load \"host\" before opening the block", 3)
		end
		local state: any = nil
		local last: any = nil
		local renders = 0
		local persisted: any = savedState
		local cwd = if args and kind == "prs" then args[1] else nil
		if kind == "prs" and savedState == nil and not opensNow and not (args and args[2]) then
			savedState = { version = 2, launchCwd = cwd }
		end
		local cx: any
		local function render()
			if state == nil then
				return
			end
			renders += 1
			last = def.view(state, cx)
			if def.title then
				def.title(state)
			end
			if encodeViews then
				jsonEncode(last) -- Tern serializes the view: it must be plain data
			end
		end
		cx = {
			pane = pane,
			cwd = cwd,
			cols = 140,
			rows = 40,
			toast = function(_self: any, level: string, text: string, sub: string?)
				table.insert(toasts, { level = level, text = text, sub = sub })
			end,
			open = function(_self: any, target: string)
				table.insert(opened, target)
				local route = routes.link
				if linked[pane] and route then
					schedule(0, function()
						route({ url = target, pane = pane, mods = { cmd = false, alt = false, shift = false, ctrl = false } }, windowCx)
					end)
				end
			end,
			copy = function(_self: any, text: string)
				table.insert(copied, text)
			end,
			render = function(_self: any)
				render()
			end,
			save = function(_self: any)
				if state ~= nil then
					persisted = jsonDecode(jsonEncode(def.save(state)))
				end
			end,
			exit = function(_self: any, _code: number) end,
			frame = function(_self: any, ops: any)
				table.insert(frames, { pane = pane, ops = ops })
			end,
			blob = function(_self: any, _bytes: string, _mime: string): string
				return "blob"
			end,
		}
		table.insert(panes, { pane = pane, cwd = cwd })
		state = def.init(cx, args or {}, savedState)
		render()
		cx:save()
		local function settle()
			render()
			cx:save()
		end
		local block: Block = {
			pane = pane,
			cx = cx,
			state = function(): any
				return state
			end,
			renders = function(): number
				return renders
			end,
			saved = function(): any
				return persisted
			end,
			render = function(): any
				render()
				return last
			end,
			view = function(): any
				return last
			end,
			press = function(name: string, mods: string?, text: string?): boolean?
				local handled = def.key(state, keyOf(name, mods, text), cx)
				if handled ~= false then
					settle()
				end
				return handled
			end,
			typeText = function(text: string)
				for _, cp in utf8.codes(text) do
					local ch = utf8.char(cp)
					local handled = def.key(state, keyOf(if ch == " " then "space" else ch, nil, ch), cx)
					if handled ~= false then
						settle()
					end
				end
			end,
			event = function(ev: { [string]: any })
				def.event(state, ev, cx)
				settle()
			end,
			edit = function(key: string, from: number, to: number, text: string, cursor: number?)
				local function editorKeyed(node: any): any
					if type(node) ~= "table" then
						return nil
					end
					if node.k == "editor" and node.p.key == key then
						return node
					end
					for _, kid in (node.c or {}) :: { any } do
						local hit = editorKeyed(kid)
						if hit ~= nil then
							return hit
						end
					end
					return nil
				end
				local drawn: any = last
				local field = editorKeyed(drawn.main) or editorKeyed(drawn.layer)
				-- Tern sends `edit` only to a block whose definition lists the feature, for an editor it draws.
				if field == nil or not table.find(def.features or {}, "edit") then
					error("no editor " .. key .. " drawn by a block with the edit feature", 2)
				end
				local len = 0
				for _, cp in utf8.codes(field.p.text or "") do
					len += if cp > 0xFFFF then 2 else 1
				end
				local after = 0
				for _, cp in utf8.codes(text) do
					after += if cp > 0xFFFF then 2 else 1
				end
				def.event(state, { ev = "edit", id = key, from = from, to = to, text = text, cursor = cursor or (math.min(from, to) + after), len = len }, cx)
				settle()
			end,
			text = function(): string
				local out: { string } = {}
				collectTexts(last, out)
				return table.concat(out, "\n")
			end,
			title = function(): string?
				return def.title(state)
			end,
			close = function()
				linked[pane] = nil
				for i, row in panes do
					if row.pane == pane then
						table.remove(panes, i)
						break
					end
				end
			end,
		}
		return block
	end
	local function open(pane: number, args: { string }?, savedState: any?): Block
		return openKind("prs", pane, args, savedState)
	end

	local world: World
	world = {
		context = context,
		sdk = sdk,
		load = load,
		reload = function(name: string): any
			for _, ev in timers do
				ev.live = false
			end
			table.clear(timers)
			local fresh = instantiate(sdk, fakeOs)
			world.load = fresh
			return fresh(name)
		end,
		now = function(): number
			return nowMs
		end,
		seconds = function(): number
			return EPOCH + nowMs // 1000
		end,
		advance = advance,
		flush = function()
			runUntil(nowMs)
		end,
		env = env,
		toasts = toasts,
		opened = opened,
		copied = copied,
		frames = frames,
		calls = calls,
		respond = function(responder: Responder)
			table.insert(responders, responder)
		end,
		-- Opt in: finish also fails when a responder registered with w.respond never answered a call.
		strictResponders = function()
			strict = true
		end,
		kv = kv,
		fs = fs,
		tern = sdk,
		panes = panes,
		blocks = blocks,
		lenses = lenses,
		open = open,
		openReview = function(pane: number, args: { string }?, savedState: any?): Block
			return openKind("review", pane, args, savedState)
		end,
		setEncodeViews = function(on: boolean)
			encodeViews = on
		end,
		setOpensNow = function(on: boolean)
			opensNow = on
		end,
		setZone = function(offset: ((number) -> number)?)
			zone = offset
		end,
		window = win,
		cx = windowCx,
		link = function(block: Block)
			linked[block.pane] = block
		end,
		click = function(url: string, pane: number?, mods: { alt: boolean? }?): any
			local handler = routes.link
			if handler == nil then
				error("load \"window\" before clicking a link", 2)
			end
			local alt = mods ~= nil and mods.alt == true
			return handler({ url = url, pane = pane or 1, mods = { cmd = false, alt = alt, shift = false, ctrl = false } }, windowCx)
		end,
		command = function(id: string, fromPalette: boolean?)
			local def = commands[id]
			if def == nil then
				error("the window registered no command " .. id, 2)
			end
			-- `available` says only whether Tern's palette lists the row: the action name (key binds, `tern ctl plugins run`)
			-- runs a hidden command too, as most cases here do. `fromPalette` is a pick from the palette, which cannot
			-- reach a hidden one.
			if fromPalette and def.available ~= nil and not def.available(windowCx) then
				error("the command " .. id .. " is not in Tern's palette now (its `available` answered false)", 2)
			end
			def.run(windowCx)
		end,
		commandDef = function(id: string): any
			return commands[id]
		end,
		-- The ids of the commands Tern's palette lists now (no `available`, or one that answers true), sorted.
		palette = function(): { string }
			local out: { string } = {}
			for id, def in commands do
				if def.available == nil or def.available(windowCx) then
					table.insert(out, id)
				end
			end
			table.sort(out)
			return out
		end,
		finish = function()
			-- Events already due are the case's to run (flush/advance); running them here shows what they would have done.
			local due = 0
			for _, ev in queue do
				if ev.live and ev.at <= nowMs then
					due += 1
				end
			end
			runUntil(nowMs)
			local problems: { string } = {}
			if #unmatched > 0 then
				table.insert(problems, "process calls no responder answered:\n  " .. table.concat(unmatched, "\n  "))
			end
			if due > 0 then
				table.insert(problems, due .. " event(s) were due but never run: end the case with w.flush() or w.advance()")
			end
			if strict then
				for i = 2, #responders do
					if matched[i] == nil then
						table.insert(problems, "responder #" .. (i - 1) .. " registered with w.respond never answered a call")
					end
				end
			end
			if #problems > 0 then
				error(table.concat(problems, "\n"), 0)
			end
		end,
	}
	return world
end
M.newWorld = newWorld

-- ---------------------------------------------------------------- cases

export type Case = { name: string, context: string, run: (World) -> () }
local cases: { Case } = {}
M.cases = cases

local function case(name: string, run: (World) -> ())
	table.insert(cases, { name = name, context = "host", run = run })
end
M.case = case

local function windowCase(name: string, run: (World) -> ())
	table.insert(cases, { name = name, context = "window", run = run })
end
M.windowCase = windowCase

-- The run log's whole records, newest first: kv `runs` (the index) read through each run's file (usage.runFile);
-- false for an entry whose file is missing, nil when there is no log.
local function loggedRuns(w: World): any
	local index: any = w.kv.get("runs")
	if index == nil then
		return nil
	end
	local out: { any } = {}
	for _, e in index do
		local text = w.fs.files["/data/plotroom/runs/" .. tostring(e.id) .. "/run.json"]
		table.insert(out, if text then jsonDecode(text) else false)
	end
	return out
end
M.loggedRuns = loggedRuns

-- ---------------------------------------------------------------- semantic models of gh and git
-- They answer process.run calls from state: a PR list per login with paging and quota headers, a repository
-- with refs, remotes and worktrees. A case changes that state (or injects a failure) and reads it back.
local function sha(c: string): string
	return string.rep(c, 40)
end
M.sha = sha

local function array(t: { any }): { any }
	arrayTags[t] = true
	return t
end
M.array = array

local function iso(t: number): string
	return os.date("!%Y-%m-%dT%H:%M:%SZ", t) :: string
end
M.iso = iso

-- One PR as `gh api graphql --jq` prints it: the shape github.parsePage reads.
local function searchItem(n: number, repo: string, updated: number, extra: { [string]: any }?): { [string]: any }
	local item: { [string]: any } = {
		number = n,
		title = "PR " .. n,
		url = "https://github.com/" .. repo .. "/pull/" .. n,
		author = "octo",
		state = "OPEN",
		isDraft = false,
		updatedAt = iso(updated),
		createdAt = iso(updated),
		head = "branch-" .. n,
		base = "main",
		additions = 1,
		deletions = 2,
		changedFiles = 3,
		comments = 4,
		labels = array({}),
		runs = array({}),
		runTotal = 0,
	}
	if extra then
		for k, v in extra do
			item[k] = v
		end
	end
	return item
end
M.searchItem = searchItem

-- One issue as `gh api graphql --jq` prints it: the shape github.parseIssuePage reads.
local function issueItem(n: number, repo: string, updated: number, extra: { [string]: any }?): { [string]: any }
	local item: { [string]: any } = {
		number = n,
		title = "Issue " .. n,
		url = "https://github.com/" .. repo .. "/issues/" .. n,
		state = "OPEN",
		reason = NULL,
		updatedAt = iso(updated),
		createdAt = iso(updated),
		author = "octo",
		comments = 4,
		labels = array({}),
		assignees = array({}),
	}
	if extra then
		for k, v in extra do
			item[k] = v
		end
	end
	return item
end
M.issueItem = issueItem

-- PRs 1..count of `repo`, the newest update first.
local function manyItems(repo: string, count: number): { { [string]: any } }
	local items: { { [string]: any } } = {}
	for i = 1, count do
		table.insert(items, searchItem(i, repo, EPOCH - i * 60))
	end
	return items
end
M.manyItems = manyItems

export type GhLimit = { limit: number, remaining: number, reset: number }
export type GhReq = { kind: string, login: string?, fields: { [string]: string }, call: Call }
export type Gh = {
	active: string, -- the account gh uses without GH_TOKEN
	tokens: { [string]: string }, -- login -> what `gh auth token --user` prints
	items: { [string]: { { [string]: any } } }, -- login -> search results, newest first
	issueItems: { [string]: { { [string]: any } } }, -- login -> issue search results, newest first
	-- query text -> what a pull request or issue search whose q contains it finds, for any login, before `items`
	-- and `issueItems` are asked (Now's fixed searches: "author:@me", "user-review-requested:@me", "assignee:@me")
	queries: { [string]: { { [string]: any } } },
	pulls: { [string]: { [string]: any } }, -- PR URL -> the item `resource(url:)` finds there; any other URL finds none
	issueDetail: { [string]: { [string]: any } }, -- "owner/repo#N" -> the detail ISSUE_DETAIL_JQ prints
	total: { [string]: number }, -- login -> issueCount when it differs from #items
	meta: { [string]: { base: string, sha: string, ref: string, headRepo: string?, headOwner: string?, state: string, baseRef: string?, title: string?, author: string?, conflicts: boolean? } }, -- "owner/repo#N" -> pulls/N as PR_JQ prints it; no headRepo: the head's repository was deleted
	checks: { [string]: { any } }, -- "owner/repo#N" -> check nodes of its latest commit
	checkTotal: { [string]: number },
	about: { [string]: { [string]: any } }, -- "owner/repo#N" -> the `about` part CHECKS_JQ prints
	evidence: { [string]: { any } }, -- "owner/repo#N" -> {head, files, runs} as EVIDENCE_JQ prints it; none: no files, no runs, head null
	history: { [string]: { any } }, -- "owner/repo@base@workflow" -> the runs `run list` prints ({conclusion, status, event?}; no event: push), newest first, kept to `--event=`'s; none: no runs
	linked: { [string]: { any } }, -- "owner/repo#ref" (an issue number or a Jira key) -> the pull requests PR_LINK_JQ prints for it: {number, title, head, branch, base}
	heads: { [string]: { any } }, -- "owner/repo@branch" -> the pull requests `pr list --head` prints for it: {number, title, state, isDraft, url}
	limits: { [string]: GhLimit }, -- login -> GraphQL quota, reported in the response headers
	repos: { [string]: { string } }, -- login -> the repositories `user/repos` lists, most recently pushed first
	inbox: { [string]: { any } }, -- login -> the notification threads `notifications?participating=true` answers with (raw API objects)
	inboxPoll: number, -- X-Poll-Interval, seconds
	inboxDenied: { [string]: boolean }, -- login -> a token that cannot read notifications (HTTP 403)
	inboxRead: { string }, -- the thread ids marked read, in order
	pageSize: number,
	override: ((GhReq) -> Reply?)?, -- answers first: a failure, a malformed page
	requests: { GhReq },
}

local function newGh(w: World): Gh
	local gh: Gh = {
		active = "octocat",
		tokens = {},
		items = {},
		issueItems = {},
		queries = {},
		issueDetail = {},
		pulls = {},
		total = {},
		meta = {},
		checks = {},
		checkTotal = {},
		about = {},
		evidence = {},
		history = {},
		linked = {},
		heads = {},
		limits = {},
		inbox = {},
		inboxPoll = 60,
		inboxDenied = {},
		inboxRead = {},
		repos = {},
		pageSize = 100,
		override = nil,
		requests = {},
	}
	local function headers(lim: GhLimit?): string
		if not lim then
			return ""
		end
		return "HTTP/2.0 200 OK\r\nX-Ratelimit-Limit: " .. lim.limit .. "\r\nX-Ratelimit-Remaining: " .. lim.remaining .. "\r\nX-Ratelimit-Reset: " .. lim.reset .. "\r\nX-Ratelimit-Resource: graphql\r\n\r\n"
	end
	-- One page of `list` after the cursor `after` ("c<offset>"), and the cursor of the next page or JSON null.
	local function page(list: { any }, after: string?): ({ any }, any)
		local offset = tonumber(string.match(after or "", "^c(%d+)$")) or 0
		local slice: { any } = {}
		for i = offset + 1, math.min(offset + gh.pageSize, #list) do
			table.insert(slice, list[i])
		end
		return array(slice), if offset + gh.pageSize < #list then "c" .. (offset + gh.pageSize) else NULL
	end
	w.respond(function(call: Call): Reply?
		local argv = call.argv
		if argv[1] ~= "gh" then
			return nil
		end
		if argv[2] == "--version" then
			return { stdout = "gh version 2.98.0\n" }
		end
		local override = gh.override
		if argv[2] == "auth" and argv[3] == "status" then
			-- the active account and every one with a token, as `gh auth status --json hosts` lists them
			local req: GhReq = { kind = "accounts", login = nil, fields = {}, call = call }
			table.insert(gh.requests, req)
			local forced = if override then override(req) else nil
			if forced then
				return forced
			end
			local list: { any } = { { state = "success", active = true, host = "github.com", login = gh.active } }
			local logins: { string } = {}
			for login in gh.tokens do
				if login ~= gh.active then
					table.insert(logins, login)
				end
			end
			table.sort(logins)
			for _, login in logins do
				table.insert(list, { state = "success", active = false, host = "github.com", login = login })
			end
			return { stdout = jsonEncode({ hosts = { ["github.com"] = list } }) }
		end
		if argv[2] == "auth" and argv[3] == "token" then
			local user = ""
			for i = 4, #argv - 1 do
				if argv[i] == "--user" then
					user = argv[i + 1]
				end
			end
			local req: GhReq = { kind = "token", login = user, fields = {}, call = call }
			table.insert(gh.requests, req)
			local forced = if override then override(req) else nil
			if forced then
				return forced
			end
			local token = gh.tokens[user]
			if token then
				return { stdout = token .. "\n" }
			end
			return { status = 1, stderr = "no oauth token found for " .. user .. "\n" }
		end
		local fields: { [string]: string } = {}
		local path: string? = nil
		local i = 2
		while i <= #argv do
			local a = argv[i]
			if (a == "-f" or a == "-F") and argv[i + 1] ~= nil then
				local k, v = string.match(argv[i + 1], "^([^=]+)=(.*)$")
				if k and v then
					fields[k] = v
				end
				i += 2
			else
				if string.match(a, "^repos/") then
					path = a
				elseif string.match(a, "^notifications") then
					path = a
				elseif string.match(a, "^user/repos") then
					path = "user/repos"
					fields.page = string.match(a, "[?&]page=(%d+)") or "1"
				end
				i += 1
			end
		end
		local kind = "other"
		if argv[2] == "pr" and argv[3] == "list" then
			kind = "head" -- the pull requests whose head is a branch
		elseif argv[2] == "run" and argv[3] == "list" then
			kind = "history" -- a workflow's recent runs on a branch
		elseif argv[2] == "repo" and argv[3] == "clone" then
			kind = "clone"
		elseif string.find(fields.query or "", "checkType: ALL", 1, true) then
			kind = "flaky" -- a pull request's Likely flaky evidence
		elseif string.find(fields.query or "", "resource(url: $q)", 1, true) then
			kind = "pull"
		elseif string.find(fields.query or "", "baseRepository { nameWithOwner }", 1, true) then
			kind = "linked" -- an issue's linked pull requests: its closing references, or a search for a Jira key
		elseif fields.q then
			kind = if string.find(fields.q, " is:issue ", 1, true) then "issue-search" else "search"
		elseif fields.o and fields.r and fields.n then
			kind = if string.find(fields.query or "", "issue(number: $n)", 1, true) then "issue" else "checks"
		elseif path == "user/repos" then
			kind = "repos"
		elseif path and string.match(path, "^notifications/threads/") then
			kind = "mark-read"
		elseif path and string.match(path, "^notifications") then
			kind = "notifications"
		elseif path then
			kind = "pr"
		end
		-- the account: the token's owner, or the active one
		local login: string? = gh.active
		local token = call.env.GH_TOKEN
		if token then
			login = nil
			for name, t in gh.tokens do
				if t == token then
					login = name
				end
			end
			if login == nil then
				return { status = 1, stderr = "gh: Bad credentials (HTTP 401)\n" }
			end
		end
		local req: GhReq = { kind = kind, login = login, fields = fields, call = call }
		table.insert(gh.requests, req)
		local forced = if override then override(req) else nil
		if forced then
			return forced
		end
		if kind == "clone" then
			return { status = 1, stderr = "gh: clone not modelled\n" }
		end
		local key = login or ""
		local lim = gh.limits[key]
		if kind == "search" or kind == "issue-search" or kind == "checks" or kind == "issue" or kind == "pull" or kind == "flaky" then
			if lim and lim.remaining <= 0 then
				return { status = 1, stdout = headers(lim), stderr = "gh: API rate limit already exceeded for user ID 1. (HTTP 403)\n" }
			end
			if lim then
				lim.remaining -= 1
			end
		end
		if kind == "search" then
			local list = gh.items[key] or {}
			for text, found in gh.queries do
				if string.find(fields.q or "", text, 1, true) then
					list = found
				end
			end
			local slice, cursor = page(list, fields.after)
			local body = jsonEncode({ total = gh.total[key] or #list, next = cursor, cost = 1, items = slice })
			return { stdout = headers(lim) .. body }
		elseif kind == "pull" then
			local item = gh.pulls[fields.q]
			local body = jsonEncode({ total = if item then 1 else 0, next = NULL, cost = 1, items = array(if item then { item } else {}) })
			return { stdout = headers(lim) .. body }
		elseif kind == "checks" then
			local id = (fields.o or "") .. "/" .. (fields.r or "") .. "#" .. (fields.n or "")
			local nodes = gh.checks[id] or {}
			local slice, cursor = page(nodes, fields.after)
			local body = jsonEncode({ total = gh.checkTotal[id] or #nodes, next = cursor, nodes = slice, about = gh.about[id] })
			return { stdout = headers(lim) .. body }
		elseif kind == "flaky" then
			local id = (fields.o or "") .. "/" .. (fields.r or "") .. "#" .. (fields.n or "")
			local body = jsonEncode(gh.evidence[id] or { head = NULL, files = array({}), runs = array({}) })
			return { stdout = headers(lim) .. body }
		elseif kind == "history" then
			local repo, branch, workflow, event = "", "", "", nil
			for j = 4, #argv do
				if argv[j - 1] == "--repo" then
					repo = (string.gsub(argv[j], "^github%.com/", ""))
				end
				branch = string.match(argv[j], "^%-%-branch=(.*)$") or branch
				workflow = string.match(argv[j], "^%-%-workflow=(.*)$") or workflow
				event = string.match(argv[j], "^%-%-event=(.*)$") or event
			end
			local runs: { any } = {}
			for _, run in (gh.history[repo .. "@" .. branch .. "@" .. workflow] or {}) :: { any } do
				if event == nil or (run.event or "push") == event then
					table.insert(runs, run)
				end
			end
			return { stdout = jsonEncode(array(runs)) }
		elseif kind == "issue-search" then
			local list = gh.issueItems[key] or {}
			for text, found in gh.queries do
				if string.find(fields.q or "", text, 1, true) then
					list = found
				end
			end
			local slice, cursor = page(list, fields.after)
			local body = jsonEncode({ total = #list, next = cursor, cost = 1, items = slice })
			return { stdout = headers(lim) .. body }
		elseif kind == "issue" then
			local id = (fields.o or "") .. "/" .. (fields.r or "") .. "#" .. (fields.n or "")
			local body = jsonEncode(gh.issueDetail[id] or { body = NULL, milestone = NULL, linked = array({}) })
			return { stdout = headers(lim) .. body }
		elseif kind == "pr" then
			local repo, n = string.match(path or "", "^repos/(.+)/pulls/(%d+)$")
			local meta = gh.meta[(repo or "") .. "#" .. (n or "")]
			if not meta then
				return { status = 1, stderr = "gh: Not Found (HTTP 404)\n" }
			end
			return { stdout = jsonEncode(meta) }
		elseif kind == "linked" then
			local repo, ref = string.match(fields.q or "", "^repo:(%S+) is:pr (.+)$")
			if not fields.q then
				repo, ref = (fields.o or "") .. "/" .. (fields.r or ""), fields.n
			end
			return { stdout = jsonEncode(array(gh.linked[(repo or "") .. "#" .. (ref or "")] or {})) }
		elseif kind == "head" then
			local repo, branch = "", ""
			for j = 4, #argv do
				if argv[j - 1] == "--repo" then
					repo = (string.gsub(argv[j], "^github%.com/", ""))
				end
				branch = string.match(argv[j], "^%-%-head=(.*)$") or branch
			end
			return { stdout = jsonEncode(array(gh.heads[repo .. "@" .. branch] or {})) }
		elseif kind == "repos" then
			-- 100 a page, as `user/repos?per_page=100&page=N` answers
			local first = ((tonumber(fields.page) or 1) - 1) * 100
			local out: { string } = {}
			for j = first + 1, math.min(first + 100, #(gh.repos[key] or {})) do
				table.insert(out, (gh.repos[key] :: { string })[j])
			end
			return { stdout = if #out > 0 then table.concat(out, "\n") .. "\n" else "" }
		elseif kind == "notifications" or kind == "mark-read" then
			if gh.inboxDenied[key] then
				return { status = 1, stderr = "gh: Resource not accessible by personal access token (HTTP 403)\n" }
			elseif kind == "mark-read" then
				table.insert(gh.inboxRead, string.match(path or "", "^notifications/threads/(%d+)$") or "")
				return { stdout = "" }
			end
			local head = "X-Poll-Interval: " .. gh.inboxPoll .. "\r\nLast-Modified: Mon, 19 Oct 2026 09:00:00 GMT\r\n\r\n"
			return { stdout = "HTTP/2.0 200 OK\r\n" .. head .. jsonEncode(array(gh.inbox[key] or {})) }
		end
		return nil
	end)
	return gh
end
M.newGh = newGh

export type AcliReq = { kind: string, argv: { string }, env: { [string]: string } } -- kind: version | auth | search | count | sprints | view | changes | owned | projects | other
export type Acli = {
	site: string?, -- the Jira site `acli jira auth status` names; nil: signed out, every jira command fails as unauthorized
	searches: { [string]: { any } }, -- --jql value -> the work items it finds, in the order acli prints them; an unlisted query finds none
	views: { [string]: any }, -- key -> the REST issue `workitem view` prints
	changes: { [string]: any }, -- key -> what `workitem view <key> --fields updated,comment` prints (Now: who changed it last); none: not found
	owned: { [string]: boolean }, -- key -> the signed-in user changed its assignee, status or priority lately (Now's CHANGED BY currentUser() count)
	projects: { any }, -- what `project list` prints
	override: ((AcliReq) -> Reply?)?, -- answers first: a failure, a malformed page
	sprints: boolean, -- whether JQL knows a Sprint field (the `sprint is EMPTY --count` probe)
	requests: { AcliReq },
}

-- Atlassian's acli as far as the Jira module reads it: `--version`, `jira auth status`, `jira workitem search|view` and
-- `jira project list`.
local function newAcli(w: World): Acli
	local acli: Acli = { site = "acme.atlassian.net", searches = {}, views = {}, changes = {}, owned = {}, projects = {}, override = nil, sprints = true, requests = {} }
	w.respond(function(call: Call): Reply?
		local argv = call.argv
		if argv[1] ~= "acli" then
			return nil
		end
		local kind = "other"
		if argv[2] == "--version" then
			kind = "version"
		elseif argv[2] == "jira" and argv[3] == "auth" and argv[4] == "status" then
			kind = "auth"
		elseif argv[2] == "jira" and argv[3] == "workitem" and (argv[4] == "search" or argv[4] == "view") then
			kind = if argv[#argv] ~= "--count" then argv[4] elseif argv[6] == "sprint is EMPTY" then "sprints" else "count"
			if kind == "view" and argv[#argv] == "updated,comment" then
				kind = "changes" -- Now asks who changed an assigned issue last (jira.yours)
			elseif kind == "count" and string.find(argv[6] or "", "CHANGED BY currentUser()", 1, true) then
				kind = "owned"
			end
		elseif argv[2] == "jira" and argv[3] == "project" and argv[4] == "list" then
			kind = "projects"
		end
		local req: AcliReq = { kind = kind, argv = argv, env = call.env }
		table.insert(acli.requests, req)
		local forced = if acli.override then acli.override(req) else nil
		if forced then
			return forced
		end
		if kind == "version" then
			return { stdout = "acli version 1.3.36-stable\n" }
		end
		local site = acli.site
		if not site then
			return { status = 1, stderr = "✗ Error: unauthorized: use 'acli jira auth login' to authenticate\n" }
		end
		if kind == "auth" then
			return { stdout = "✓ Authenticated\n  Site: " .. site .. "\n  Email: ann@example.com\n  Authentication Type: oauth_global\n" }
		elseif kind == "sprints" then
			if acli.sprints then
				return { stdout = "✓ Number of work items in the search: 0\n" }
			end
			return { status = 1, stderr = "✗ Error: failed to parse JQL query: field 'sprint' does not exist or you do not have permission to view it.\n" }
		elseif kind == "changes" then
			local item = acli.changes[argv[5] or ""]
			if item == nil then
				return { status = 1, stderr = "✗ Error: Issue does not exist or you do not have permission to see it.\n" }
			end
			return { stdout = jsonEncode(item) .. "\n" }
		elseif kind == "owned" then
			local key = string.match(argv[6] or "", "^key = (%S+) AND") or ""
			return { stdout = "✓ Number of work items in the search: " .. (if acli.owned[key] then 1 else 0) .. "\n" }
		elseif kind == "count" then
			return { stdout = "✓ Number of work items in the search: " .. #(acli.searches[argv[6]] or {}) .. "\n" }
		elseif kind == "search" then
			local jql = ""
			for i = 5, #argv - 1 do
				if argv[i] == "--jql" then
					jql = argv[i + 1]
				end
			end
			local items = acli.searches[jql] or {}
			local cap = if table.find(argv, "--paginate") then nil else tonumber(argv[table.find(argv, "--limit") and (table.find(argv, "--limit") :: number) + 1 or 0])
			if cap and #items > cap then
				local cut: { any } = {}
				for i = 1, cap do
					cut[i] = items[i]
				end
				items = cut
			end
			return { stdout = if #items > 0 then jsonEncode(array(items)) .. "\n" else "[\n  null\n]\n" }
		elseif kind == "view" then
			local item = acli.views[argv[5] or ""]
			if item == nil then
				return { status = 1, stderr = "✗ Error: Issue does not exist or you do not have permission to see it.\n" }
			end
			return { stdout = jsonEncode(item) .. "\n" }
		elseif kind == "projects" then
			return { stdout = jsonEncode(array(acli.projects)) .. "\n" }
		end
		return nil
	end)
	return acli
end
M.newAcli = newAcli

-- A work item as `acli jira workitem search` prints it; `fields` replaces or adds members of its `fields`.
local function jiraItem(key: string, summary: string, fields: { [string]: any }?): { [string]: any }
	local f: { [string]: any } = {
		summary = summary,
		status = { name = "To Do", statusCategory = { key = "new" } },
		issuetype = { name = "Task" },
		priority = { name = "Medium" },
		reporter = { displayName = "Ann Lee" },
		assignee = NULL,
		labels = array({}),
	}
	if fields then
		for k, v in fields do
			f[k] = v
		end
	end
	return { key = key, fields = f }
end
M.jiraItem = jiraItem

-- git's refname rules, as far as generated names can break them (git check-ref-format).
local function validRef(name: string): boolean
	if name == "" or name == "@" or string.find(name, "..", 1, true) or string.find(name, "//", 1, true) or string.find(name, "@{", 1, true) then
		return false
	end
	local last = string.sub(name, -1)
	if last == "/" or last == "." or string.find(name, "%c") then
		return false
	end
	for _, ch in { " ", "~", "^", ":", "?", "*", "[", "\\" } do
		if string.find(name, ch, 1, true) then
			return false
		end
	end
	for part in string.gmatch(name, "[^/]+") do
		if string.sub(part, 1, 1) == "." or string.sub(part, -5) == ".lock" then
			return false
		end
	end
	return true
end
M.validRef = validRef

export type GitWorktree = { path: string, branch: string?, head: string, locked: boolean, prunable: boolean? }
export type Git = {
	root: string,
	commonDir: string?, -- what `rev-parse --git-common-dir` says; nil: `<root>/.git`
	remotes: { [string]: { string } }, -- name -> urls: `remote get-url --all` lists them, fetch uses the first
	served: { [string]: string }, -- what the remote serves (refs/pull/N/head, refs/heads/<branch>) -> sha
	defaultBranch: string?, -- the branch the remote's HEAD points at, as `ls-remote --symref` says; nil: it says none
	refs: { [string]: string }, -- local refs -> sha
	config: { [string]: string }, -- the repository's config as `git config <key> <value>` wrote it
	worktrees: { GitWorktree }, -- [1] is the main worktree
	dirty: { [string]: string }, -- worktree path -> its changes, the entries of `status --porcelain=v2` output
	unpushed: { [string]: number }, -- worktree path -> commits its branch holds that its upstream lacks (none: no upstream)
	ignored: { [string]: string }, -- worktree path -> what `ls-files -z -o -i --exclude-standard --directory` lists there (NUL-separated paths; none: nothing ignored)
	stranded: { [string]: boolean }, -- detached worktree path -> its HEAD holds a commit no branch, tag or remote ref reaches
	ahead: { [string]: boolean }, -- branch -> it holds commits its fetched ref lacks: `merge-base --is-ancestor` says no
	unmerged: { [string]: boolean }, -- branch -> `branch -d` refuses it: its commits are merged nowhere
	fail: { [string]: Reply }, -- "fetch", "status", "worktree add", "rev-parse HEAD"... -> the answer instead of the model's
	lockFetch: { winner: string? }?, -- another window holds the ref's lock; `winner` is the sha it leaves there
	onFetch: (() -> ())?, -- runs inside every fetch: the remote moves
	onAdd: (() -> ())?, -- runs before every worktree add: another window acts
	afterAdd: ((string) -> ())?, -- a post-checkout hook: runs after a worktree was added
	log: { string }, -- the arguments of every command, joined by spaces
	notes: { [string]: string }, -- `git config --local <key> <value>` writes (Plotroom's branch notes), kept apart from `config`
	counts: { [string]: number }, -- head sha -> commits it has over any base: `rev-list --count` says it
	pushes: { string }, -- the arguments of every `git push`
	pushFail: Reply?, -- the answer of every push instead of success: a non-fast-forward rejection
}

local gitFallback: { [any]: boolean } = (setmetatable({}, { __mode = "k" }) :: any)

-- `git worktree list --porcelain -z` of the model as it stands: one record per worktree, the main one first.
local function porcelain(g: Git): string
	local out: { string } = {}
	for _, t in g.worktrees do
		table.insert(out, "worktree " .. t.path .. "\0")
		table.insert(out, "HEAD " .. t.head .. "\0")
		table.insert(out, if t.branch then "branch " .. t.branch .. "\0" else "detached\0")
		if t.locked then
			table.insert(out, "locked\0")
		end
		if t.prunable then
			table.insert(out, "prunable gitdir file points to non-existent location\0")
		end
		table.insert(out, "\0")
	end
	return table.concat(out)
end
M.porcelain = porcelain

local function newGit(w: World, root: string): Git
	local g: Git = {
		root = root,
		commonDir = nil,
		remotes = {},
		served = {},
		defaultBranch = nil,
		refs = { ["refs/heads/main"] = sha("1") },
		config = {},
		worktrees = { { path = root, branch = "refs/heads/main", head = sha("1"), locked = false } },
		dirty = {},
		ignored = {},
		unpushed = {},
		stranded = {},
		ahead = {},
		unmerged = {},
		fail = {},
		lockFetch = nil,
		onFetch = nil,
		onAdd = nil,
		afterAdd = nil,
		log = {},
		notes = {},
		counts = {},
		pushes = {},
		pushFail = nil,
	}
	w.fs.dirs[root] = true
	w.fs.dirs[root .. "/.git"] = true
	if not gitFallback[w] then
		-- the oldest responder: a directory no modelled repository owns
		gitFallback[w] = true
		w.respond(function(call: Call): Reply?
			if call.argv[1] ~= "git" or call.argv[2] ~= "-C" then
				return nil
			end
			local dir = cleanPath(call.argv[3] or "")
			if not w.fs.dirs[dir] then
				return { status = 128, stderr = "fatal: cannot change to '" .. dir .. "': No such file or directory\n" }
			end
			return { status = 128, stderr = "fatal: not a git repository (or any of the parent directories): .git\n" }
		end)
		-- omp's worktrees directory, as `omp config get worktree.base --json` reports a set value
		w.respond(function(call: Call): Reply?
			local a = call.argv
			if a[1] == "omp" and a[2] == "config" and a[3] == "get" and a[4] == "worktree.base" then
				return { stdout = '{"key":"worktree.base","value":"/wt","type":"string"}\n' }
			end
			return nil
		end)
		-- the real path of the worktrees directory: itself unless a case answers first (no symlinks in the model)
		w.respond(function(call: Call): Reply?
			local a = call.argv
			if a[1] == "sh" and a[2] == "-c" and a[4] == "sh" and a[5] then
				return { stdout = a[5] }
			end
			return nil
		end)
	end
	local function worktreeOf(dir: string): GitWorktree?
		local best: GitWorktree? = nil
		for _, t in g.worktrees do
			if dir == t.path or string.sub(dir, 1, #t.path + 1) == t.path .. "/" then
				if best == nil or #t.path > #best.path then
					best = t
				end
			end
		end
		return best
	end
	w.respond(function(call: Call): Reply?
		local argv = call.argv
		-- `omp worktree add -q -C <root> <args…>` is modelled as the `git worktree add` it performs
		if argv[1] == "omp" and argv[2] == "worktree" and argv[3] == "add" and argv[4] == "-q" and argv[5] == "-C" then
			local as: { string } = { "git", "-C", argv[6], "worktree", "add" }
			for i = 7, #argv do
				table.insert(as, argv[i])
			end
			argv = as
		end
		if argv[1] ~= "git" or argv[2] ~= "-C" or not argv[3] then
			return nil
		end
		local dir = cleanPath(argv[3])
		local here = worktreeOf(dir)
		if not here then
			return nil
		end
		local args: { string } = {}
		for i = 4, #argv do
			table.insert(args, argv[i])
		end
		local sub = args[1] or ""
		local key = sub
		if sub == "worktree" then
			key = "worktree " .. (args[2] or "")
		elseif sub == "rev-parse" and args[2] == "HEAD" then
			key = "rev-parse HEAD"
		end
		table.insert(g.log, table.concat(args, " "))
		local forced = g.fail[key]
		if forced then
			return forced
		end
		if sub == "rev-parse" then
			local a = args[2]
			if a == "--show-toplevel" then
				return { stdout = here.path .. "\n" }
			elseif a == "--path-format=absolute" and args[3] == "--git-common-dir" then
				return { stdout = (g.commonDir or g.root .. "/.git") .. "\n" }
			elseif a == "HEAD" then
				return { stdout = here.head .. "\n" }
			elseif a == "--verify" and args[3] == "HEAD" then
				return { stdout = here.head .. "\n" }
			elseif a == "--abbrev-ref" then
				return { status = 128, stderr = "fatal: no upstream configured\n" }
			elseif a == "--verify" and args[3] == "--quiet" then
				local at = g.refs[args[4] or ""]
				if at then
					return { stdout = at .. "\n" }
				end
				return { status = 1 }
			end
		elseif sub == "remote" and args[2] == nil then
			local names: { string } = {}
			for name in g.remotes do
				table.insert(names, name)
			end
			table.sort(names)
			return { stdout = if #names > 0 then table.concat(names, "\n") .. "\n" else "" }
		elseif sub == "remote" and args[2] == "get-url" and args[3] == "--all" then
			local urls = g.remotes[args[4] or ""]
			if not urls then
				return { status = 2, stderr = "error: No such remote '" .. (args[4] or "") .. "'\n" }
			end
			return { stdout = table.concat(urls, "\n") .. "\n" }
		elseif sub == "remote" and args[2] == "get-url" then
			-- `remote get-url [--push] <name>`: its first URL (the model keeps no separate push URL)
			local name = if args[3] == "--push" then args[4] else args[3]
			local urls = g.remotes[name or ""]
			if not urls then
				return { status = 2, stderr = "error: No such remote '" .. (name or "") .. "'\n" }
			end
			return { stdout = urls[1] .. "\n" }
		elseif sub == "ls-files" then
			return { stdout = g.ignored[here.path] or "" }
		elseif sub == "status" then
			-- `--porcelain=v2 --branch`: header lines, then the entries; the upstream lines only for a branch that has one
			local head = "# branch.oid " .. here.head .. "\n# branch.head main\n"
			local ahead = g.unpushed[here.path]
			if ahead then
				head ..= "# branch.upstream origin/main\n# branch.ab +" .. ahead .. " -0\n"
			end
			return { stdout = head .. (g.dirty[here.path] or "") }
		elseif sub == "config" and args[2] == "--local" and args[3] == "--get-regexp" then
			local out: { string } = {}
			for k, v in g.notes do
				if string.match(k, "^branch%..+%.plotroom%a+$") then
					table.insert(out, k .. " " .. v)
				end
			end
			table.sort(out)
			return if #out == 0 then { status = 1 } else { stdout = table.concat(out, "\n") .. "\n" }
		elseif sub == "config" and args[2] == "--local" and args[4] ~= nil and args[5] == nil then
			g.notes[args[3] or ""] = args[4]
			return {}
		elseif sub == "for-each-ref" then
			local prefix = args[3] or ""
			local out: { string } = {}
			for ref, at in g.refs do
				if string.sub(ref, 1, #prefix) == prefix then
					table.insert(out, at .. " " .. ref)
				end
			end
			table.sort(out)
			return { stdout = if #out > 0 then table.concat(out, "\n") .. "\n" else "" }
		elseif sub == "symbolic-ref" then
			return if here.branch then { stdout = here.branch .. "\n" } else { status = 1 }
		elseif sub == "rev-list" and args[2] == "-n" then
			-- `rev-list -n 1 HEAD --not --branches --remotes --tags`: a commit of HEAD no ref reaches, if the model has one
			return { stdout = if g.stranded[here.path] then here.head .. "\n" else "" }
		elseif sub == "rev-list" and args[2] == "--count" then
			local at = string.match(args[3] or "", "%.%.(%x+)$") or ""
			return { stdout = tostring(g.counts[at] or 0) .. "\n" }
		elseif sub == "log" then
			local at = string.match(args[5] or "", "%.%.(%x+)$") or ""
			local out: { string } = {}
			for i = 1, math.min(g.counts[at] or 0, 20) do
				table.insert(out, string.sub(at, 1, 7) .. " commit " .. i)
			end
			return { stdout = if #out > 0 then table.concat(out, "\n") .. "\n" else "" }
		elseif sub == "push" then
			table.insert(g.pushes, table.concat(args, " "))
			return g.pushFail or { stderr = "To remote\n" }
		elseif sub == "config" and args[2] ~= nil and args[3] ~= nil and args[4] == nil then
			g.config[args[2]] = args[3]
			return {}
		elseif sub == "ls-remote" and args[2] == "--symref" then
			-- `ls-remote --symref <remote> HEAD refs/heads/*`: where HEAD points, HEAD itself, then every branch the remote serves
			if not g.remotes[args[3] or ""] then
				return { status = 128, stderr = "fatal: '" .. tostring(args[3]) .. "' does not appear to be a git repository\n" }
			end
			local out: { string } = {}
			local default = g.defaultBranch
			local tip = if default then g.served["refs/heads/" .. default] else nil
			if default and tip then
				table.insert(out, "ref: refs/heads/" .. default .. "\tHEAD\n" .. tip .. "\tHEAD\n")
			end
			local heads: { string } = {}
			for ref in g.served do
				if string.sub(ref, 1, 11) == "refs/heads/" then
					table.insert(heads, ref)
				end
			end
			table.sort(heads)
			for _, ref in heads do
				table.insert(out, g.served[ref] .. "\t" .. ref .. "\n")
			end
			return { stdout = table.concat(out) }
		elseif sub == "check-ref-format" then
			-- `check-ref-format --branch <name>`: a valid name is echoed, anything else is refused
			local name = args[3] or ""
			if args[2] == "--branch" and validRef("refs/heads/" .. name) then
				return { stdout = name .. "\n" }
			end
			return { status = 128, stderr = "fatal: '" .. name .. "' is not a valid branch name\n" }
		elseif sub == "worktree" and args[2] == "list" then
			return { stdout = porcelain(g) }
		elseif sub == "fetch" then
			local onFetch = g.onFetch
			if onFetch then
				onFetch()
			end
			local remote, spec = args[4], args[5]
			if not remote or not g.remotes[remote] then
				return { status = 128, stderr = "fatal: '" .. tostring(remote) .. "' does not appear to be a git repository\n" }
			end
			local src, dst = string.match(spec or "", "^%+?([^:]+):(.+)$")
			if not src or not dst or not validRef(dst) then
				return { status = 128, stderr = "fatal: invalid refspec '" .. tostring(spec) .. "'\n" }
			end
			local lock = g.lockFetch
			if lock then
				if lock.winner then
					g.refs[dst] = lock.winner
				end
				return { status = 1, stderr = "error: cannot lock ref '" .. dst .. "': Unable to create '" .. g.root .. "/.git/" .. dst .. ".lock': File exists.\n" }
			end
			local served = g.served[src]
			if not served then
				return { status = 128, stderr = "fatal: couldn't find remote ref " .. src .. "\n" }
			end
			g.refs[dst] = served
			return { stderr = "From " .. remote .. "\n" }
		elseif sub == "worktree" and args[2] == "add" then
			local onAdd = g.onAdd
			if onAdd then
				onAdd()
			end
			local newBranch: string? = nil
			local target: string
			local commit: string
			if args[3] == "-b" then
				newBranch, target, commit = args[4], cleanPath(args[5] or ""), args[6] or ""
			else
				target, commit = cleanPath(args[3] or ""), args[4] or ""
			end
			if w.fs.dirs[target] or w.fs.files[target] then
				return { status = 128, stderr = "fatal: '" .. target .. "' already exists\n" }
			end
			local branchRef: string
			local head: string
			if newBranch then
				branchRef = "refs/heads/" .. newBranch
				if not validRef(branchRef) then
					return { status = 255, stderr = "fatal: '" .. newBranch .. "' is not a valid branch name\n" }
				end
				if g.refs[branchRef] then
					return { status = 255, stderr = "fatal: a branch named '" .. newBranch .. "' already exists\n" }
				end
				head = commit
				g.refs[branchRef] = head
			else
				branchRef = "refs/heads/" .. commit
				local tip = g.refs[branchRef]
				if not tip then
					return { status = 128, stderr = "fatal: invalid reference: " .. commit .. "\n" }
				end
				for _, t in g.worktrees do
					if t.branch == branchRef then
						return { status = 128, stderr = "fatal: '" .. commit .. "' is already checked out at '" .. t.path .. "'\n" }
					end
				end
				head = tip
			end
			table.insert(g.worktrees, { path = target, branch = branchRef, head = head, locked = false })
			local cur = target
			while cur ~= "/" and not w.fs.dirs[cur] do
				w.fs.dirs[cur] = true
				cur = parentOf(cur)
			end
			local hook = g.afterAdd
			if hook then
				hook(target)
			end
			return { stderr = "Preparing worktree\n" }
		elseif sub == "worktree" and args[2] == "remove" then
			-- never forced: git refuses a worktree with changes, a main one and an unknown one
			local target = cleanPath(args[3] or "")
			local at = 0
			for i, t in g.worktrees do
				if t.path == target then
					at = i
				end
			end
			if at == 0 then
				return { status = 128, stderr = "fatal: '" .. target .. "' is not a working tree\n" }
			elseif at == 1 then
				return { status = 128, stderr = "fatal: '" .. target .. "' is a main working tree\n" }
			elseif (g.dirty[target] or "") ~= "" then
				-- git speaks the user's language unless the caller pins the C locale
				local why = if call.env.LC_ALL == "C" then "contains modified or untracked files, use --force to delete it" else "enthält geänderte oder unversionierte Dateien, benutzen Sie --force zum Löschen"
				return { status = 128, stderr = "fatal: '" .. target .. "' " .. why .. "\n" }
			end
			table.remove(g.worktrees, at)
			for folder in w.fs.dirs do
				if folder == target or string.sub(folder, 1, #target + 1) == target .. "/" then
					w.fs.dirs[folder] = nil
				end
			end
			return {}
		elseif sub == "merge-base" and args[2] == "--is-ancestor" then
			-- exit 0: yes, 1: no, 128: a name that is no commit
			local branch, ref = args[3] or "", args[4] or ""
			-- git resolves a short name as a tag before a branch of the same name; a full name is exact
			local full = if g.refs[branch] then branch elseif g.refs["refs/tags/" .. branch] then "refs/tags/" .. branch elseif g.refs["refs/heads/" .. branch] then "refs/heads/" .. branch else nil
			if not full or not g.refs[ref] then
				return { status = 128, stderr = "fatal: Not a valid object name " .. (if g.refs[ref] then branch else ref) .. "\n" }
			end
			local head = string.match(full, "^refs/heads/(.+)$")
			return { status = if (if head then g.ahead[head] else g.refs[full] ~= g.refs[ref]) then 1 else 0 }
		elseif sub == "branch" and (args[2] == "-d" or args[2] == "-D") then
			local name = args[3] or ""
			if not g.refs["refs/heads/" .. name] then
				return { status = 1, stderr = "error: branch '" .. name .. "' not found\n" }
			end
			for _, t in g.worktrees do
				if t.branch == "refs/heads/" .. name then
					return { status = 1, stderr = "error: cannot delete branch '" .. name .. "' used by worktree at '" .. t.path .. "'\n" }
				end
			end
			if args[2] == "-d" and g.unmerged[name] then
				return { status = 1, stderr = "error: the branch '" .. name .. "' is not fully merged\nhint: If you are sure you want to delete it, run 'git branch -D " .. name .. "'\n" }
			end
			g.refs["refs/heads/" .. name] = nil
			return { stdout = "Deleted branch " .. name .. "\n" }
		elseif sub == "update-ref" and args[2] == "-d" then
			g.refs[args[3] or ""] = nil
			return {}
		end
		return nil
	end)
	return g
end
M.newGit = newGit

local function snapshot(g: Git): string
	return jsonEncode({ refs = g.refs, worktrees = g.worktrees, dirty = g.dirty, config = g.config })
end
M.snapshot = snapshot

-- How many logged commands from entry `from`+1 on start with `prefix`.
local function countLog(g: Git, prefix: string, from: number?): number
	local n = 0
	for i = (from or 0) + 1, #g.log do
		local line = g.log[i]
		-- Plotroom's own branch bookkeeping (config --local branch.<b>.plotroom…) is not what these counts are about.
		if string.sub(line, 1, #prefix) == prefix and not string.match(line, "^config %-%-local branch%..+%.plotroom%a+ ") then
			n += 1
		end
	end
	return n
end
M.countLog = countLog

-- The logged commands from entry `from`+1 on.
local function logFrom(g: Git, from: number): { string }
	local out: { string } = {}
	for i = from + 1, #g.log do
		table.insert(out, g.log[i])
	end
	return out
end
M.logFrom = logFrom

export type Worktree = typeof(require("../worktree"))

export type Scene = { git: Git, gh: Gh, repo: string, number: number, root: string, dir: string, target: string, branch: string, ref: string, launch: string }

-- A checkout of owner/name at /work/<name> whose origin is github.com/owner/name, with PR `n` at sha("b") on both the
-- remote and gh: from the same repository, on head branch `feature` (which the remote serves too). Its worktree is
-- the folder `dir` of omp's worktrees directory, /wt.
local function scene(w: World, worktree: Worktree, owner: string, name: string, n: number): Scene
	local root = "/work/" .. name
	local g = newGit(w, root)
	local repo = owner .. "/" .. name
	g.remotes.origin = { "https://github.com/" .. repo .. ".git" }
	g.served["refs/pull/" .. n .. "/head"] = sha("b")
	g.served["refs/heads/feature"] = sha("b")
	local gh = newGh(w)
	gh.meta[repo .. "#" .. n] = { base = repo, sha = sha("b"), ref = "feature", headRepo = repo, headOwner = owner, state = "open", baseRef = "main", title = "Add a feature", author = "ann" }
	w.fs.dirs[root .. "/src"] = true
	local dir = "plotroom-" .. string.lower(owner) .. "_" .. string.lower(name) .. "-pr-" .. n
	return {
		git = g,
		gh = gh,
		repo = repo,
		number = n,
		root = root,
		dir = dir,
		target = "/wt/" .. dir,
		branch = "feature",
		ref = worktree.prRef(owner, name, n),
		launch = root .. "/src",
	}
end
M.scene = scene

-- The commands spawned after entry `from` of the world's calls, every argument joined by spaces.
local function ranSince(w: World, from: number): { string }
	local out: { string } = {}
	for i = from + 1, #w.calls do
		table.insert(out, table.concat(w.calls[i].argv, " "))
	end
	return out
end
M.ranSince = ranSince

-- How many spawned commands read exactly `line`, every argument joined by spaces.
local function countCalls(w: World, line: string): number
	local n = 0
	for _, call in w.calls do
		if table.concat(call.argv, " ") == line then
			n += 1
		end
	end
	return n
end
M.countCalls = countCalls

-- The first node of a view (itself included) whose props carry `key`, and `kind` when given.
local function findKey(node: any, key: string, kind: string?): any
	if type(node) ~= "table" then
		return nil
	end
	local props: any = node.p
	if type(props) == "table" and props.key == key and (kind == nil or node.k == kind) then
		return node
	end
	local kids: any = node.c
	if type(kids) == "table" then
		for _, kid in kids do
			local hit = findKey(kid, key, kind)
			if hit ~= nil then
				return hit
			end
		end
	end
	return nil
end
M.findKey = findKey

-- The queue view's picker node, its props, and the PR ids the picker lists in order.
local function pickerNode(b: Block): any
	local view: any = b.view()
	return view.layer.c[1]
end
M.pickerNode = pickerNode

-- A click on the pull request preview's tab `tab` (overview, checks, threads, reviewers); it stays as the selection moves.
function M.showTab(b: Block, tab: string)
	b.event({ ev = "select", id = "layer.queue.tabs", item = tab })
end

-- The value of the preview's stat tile `label` (its first word suffices: "Changes" for "Changes · 3 files") as text,
-- with its tone; nil when there is none.
function M.statOf(b: Block, label: string): (string?, string?)
	local strip: any = M.findKey(pickerNode(b), "stats", "stats")
	for _, t in if strip then strip.p.items else {} do
		if t.label == label or string.find(t.label, label .. " · ", 1, true) == 1 then
			if type(t.value) == "string" then
				return t.value, t.tone
			end
			local out: { string } = {}
			for _, s in t.value do
				table.insert(out, if type(s) == "table" then s.t else s)
			end
			return table.concat(out), t.tone
		end
	end
	return nil
end

local function pickerOf(b: Block): any
	return pickerNode(b).p
end
M.pickerOf = pickerOf

-- The preview's Working line as "clock <s>" or "clock <s> bar <percent>": the age its `elapsed` node was sent and its
-- `meter`'s value; nil when the preview has none.
local function workingOf(b: Block): string?
	local row = findKey(pickerNode(b), "working", "row")
	if not row then
		return nil
	end
	local clock, bar = findKey(row, "clock", "elapsed"), findKey(row, "bar", "meter")
	local out = "clock " .. (clock.p.age / 1000)
	return if bar then out .. string.format(" bar %d", math.floor(bar.p.value * 100)) else out
end
M.workingOf = workingOf

-- A picker row's clock facts as workingOf reads them; nil when it has none.
local function clockFacts(item: any): string?
	local facts = item.facts
	if not facts then
		return nil
	end
	local out = "clock " .. (facts.clock / 1000)
	return if facts.bar then out .. string.format(" bar %d", math.floor(facts.bar * 100)) else out
end
M.clockFacts = clockFacts

-- Helpers shared by several case files, in one table.
local hx = {}
M.hx = hx

-- Tern draws an unknown icon name as a blank square. These are names of Tern's built-in icon set (0.9.8) that Plotroom
-- uses; add one only after finding it in Tern's set (a `<name><svg` entry in the Tern binary).
local TERN_ICONS = { "inbox", "merge", "list-checks", "folder", "sparkle", "pen", "warn", "chev", "chev-r" }

-- Whether `name` is an icon Tern draws.
function hx.ternIcon(name: any): boolean
	return table.find(TERN_ICONS, name) ~= nil
end

-- Writes `text` in block `b`'s Compose overlay and hands it on with ⌘↵ (nil: Esc instead), then lets the window take
-- it on through the overlay's link.
function hx.compose(w: World, b: Block, text: string?)
	assert(b.state().composing, "the block shows no Compose overlay")
	if text then
		b.press("paste", nil, text)
		b.press("enter", "m")
	else
		b.press("escape")
	end
	w.flush()
end

-- A Board's columns as "column: card ids" (the fold's only while it is open) and the node id of its selected card;
-- nil, nil when the block shows no Board.
function hx.board(b: Block): ({ string }?, string?)
	local node = findKey(pickerNode(b), "board", "col")
	if not node then
		return nil, nil
	end
	local cols: { string } = {}
	local selected: string? = nil
	for _, group in node.c do
		if group.p.key == "lanes" or group.p.key == "fold" then
			for _, col in group.c do
				-- each column is a card; an empty one holds an `empty` node in its scroller's place
				local list = findKey(col, "list", "scroll")
				local ids: { string } = {}
				for _, card in (if list then list.c else {}) :: { any } do
					table.insert(ids, card.p.key)
					if card.p.selected then
						selected = "layer.queue.board." .. group.p.key .. "." .. col.p.key .. ".list." .. card.p.key
					end
				end
				table.insert(cols, col.p.key .. ": " .. table.concat(ids, " "))
			end
		end
	end
	return cols, selected
end

-- The settings view's page props: the side sheet in the layer, after the queue's picker.
local function prefsOf(b: Block): any
	local view: any = b.view()
	return findKey(view.layer, "settings", "prefs").p
end
M.prefsOf = prefsOf

local function prLink(kind: string, repo: string, n: number): string
	return M.tokened("plotroom://github/" .. kind .. "/" .. repo .. "/" .. n)
end
M.prLink = prLink

-- The link of the card's button that runs saved prompt `id` on PR `repo`#`n`.
local function runLink(repo: string, n: number, id: string): string
	return M.tokened("plotroom://github/run/" .. repo .. "/" .. n .. "/" .. id)
end
M.runLink = runLink

-- The queue surface of pane 1: the PR's buttons, as Tern shows host.luau's picker. (A linked block adds its own main
-- region: see `linkQueue`.)
local function listPr(w: World, repo: string, n: number)
	w.window.surfaces[1] = {
		layer = {
			id = "layer",
			c = {
				{
					id = "layer.queue",
					c = {
						{ id = "layer.queue.buttons.open", p = { href = prLink("open", repo, n) } },
						{ id = "layer.queue.buttons.worktree", p = { href = prLink("worktree", repo, n) } },
						{ id = "layer.queue.buttons.agent", p = { href = prLink("agent", repo, n) } },
					},
				},
			},
		},
	}
end
M.listPr = listPr

-- What a user who has used Plotroom a while has saved, which most queue cases run on: the one-key shortcuts Plotroom
-- bound by default before only the command palette had a key, the Get started checklist dismissed (previews show only
-- the item) and Summaries off (a preview spawns no omp). `newWorld` starts at the factory defaults; the queue scenes
-- (`hostScene`, `linkQueue`) seed this on top (a store the case saved first is kept), and a case about a default clears its store after the scene
-- (`w.kv.store.keys = nil :: any`, `w.kv.store["get-started"] = nil :: any`, `w.kv.store.summary = nil :: any`).
local function seed(w: World, key: string, value: any)
	if w.kv.store[key] == nil then
		w.kv.put(key, value)
	end
end

function hx.configured(w: World)
	seed(w, "keys", {
		down = "j",
		up = "k",
		left = "h",
		right = "l",
		worktree = "w",
		goto = "g",
		agent = "a",
		agentgo = "G",
		seen = "m",
		snooze = "z",
		snoozed = "Z",
		sort = "o",
		search = "/",
		refresh = "r",
		settings = "s",
		help = "?",
		["wt-cleanup"] = "u",
		["wt-remove"] = "d",
	})
	seed(w, "get-started", { dismissed = true })
	seed(w, "summary", { off = true })
end

-- The views most cases run on, saved as a user keeps them: ungrouped and unsorted, so the list is the search's order.
-- A store the case saved already is kept. Cases about the default views (KINDS seeds) clear them first.
function hx.fixtureViews(w: World)
	if w.kv.get("views-prs") == nil then
		w.kv.put("views-prs", { version = 1, nextId = 3, items = array({
			{ id = "v1", name = "My PRs", integration = "github", query = "is:open author:@me", group = "none", prompts = array({}) },
			{ id = "v2", name = "Review requested", integration = "github", query = "is:open review-requested:@me", group = "none", prompts = array({}) },
		}) })
	end
	if w.kv.get("views-issues") ~= nil then
		return
	end
	w.kv.put("views-issues", { version = 1, nextId = 5, items = array({
		{ id = "v1", name = "Assigned to me", integration = "github", query = "is:open assignee:@me", group = "none", prompts = array({}) },
		{ id = "v2", name = "Created by me", integration = "github", query = "is:open author:@me", group = "none", prompts = array({}) },
		{ id = "v3", name = "Assigned to me", integration = "jira", query = "assignee = currentUser() AND statusCategory != Done", group = "none", prompts = array({}) },
		{ id = "v4", name = "Created by me", integration = "jira", query = "reporter = currentUser() AND statusCategory != Done", group = "none", prompts = array({}) },
	}) })
end

-- The Plotroom block of pane 1, opened in the scene's checkout and listing its PR, linked to the window: the window's
-- requests reach its host half, which runs git, gh and omp, and the answers come back.
local function linkQueue(w: World, s: Scene): Block
	w.load("host")
	hx.configured(w)
	hx.fixtureViews(w)
	s.gh.items.octocat = { searchItem(s.number, s.repo, EPOCH - 60) }
	listPr(w, s.repo, s.number)
	local b = w.open(1, { s.launch })
	w.link(b)
	w.flush()
	return b
end
M.linkQueue = linkQueue

-- The worktree card the block shows for its selected PR, nil when none.
local function cardOf(b: Block): any
	return findKey(pickerNode(b), "worktree", "card")
end
M.cardOf = cardOf

-- The queue surface of pane 1 as the selected PR's own card shows it: the links of the block's real view, with the ids
-- Tern gives them. (`listPr` lists links for a PR the block need not be showing.)
local function cardSurface(w: World, b: Block)
	w.window.surfaces[1] = { layer = { id = "layer", c = { tspOf(pickerNode(b), "layer.queue") } } }
end
M.cardSurface = cardSurface

-- Every string the worktree card shows. (`Block.text` also holds the hidden answers to the window: JSON that can repeat
-- a reason the card no longer shows.)
local function cardText(b: Block): string
	local out: { string } = {}
	collectTexts(cardOf(b), out)
	return table.concat(out, "\n")
end
M.cardText = cardText

-- The shell commands the worktree card offers under `which` (its section's key: "update"), one per line; nil when none.
local function commandsOf(b: Block, which: string): string?
	local section = findKey(cardOf(b), which, "section")
	local md: any = if section then findKey(section, "commands", "md") else nil
	return if md then string.match(md.p.text, "^```sh\n(.-)\n```$") else nil
end
M.commandsOf = commandsOf

-- The text of the badges in the worktree card's status row, in order.
local function chipsOf(b: Block): { string }
	local out: { string } = {}
	local row: any = findKey(cardOf(b), "status", "row")
	local chips: { any } = if row then row.c else {}
	for _, chip in chips do
		table.insert(out, chip.p.text)
	end
	return out
end
M.chipsOf = chipsOf

-- A click on the card's button `key`, as Tern sends it: the button's own id, with the action it was given.
local function pressCard(b: Block, key: string)
	local item: any = findKey(cardOf(b), key, "button")
	b.event({ ev = "action", id = "layer.queue.worktree.actions." .. key, act = item.p.actions.click })
end
M.pressCard = pressCard

-- The confirm overlay the block shows over the queue; nil when it shows none.
local function confirmOf(b: Block): any
	return findKey(b.view().layer, "confirm", "overlay")
end
M.confirmOf = confirmOf

-- The Worktree badge of queue row `row` (the first by default); nil when it has none.
local function badgeOf(b: Block, row: number?): any
	local item: any = pickerOf(b).items[row or 1]
	local badges: any = if item then item.badges else nil
	for _, badge in badges or {} do
		if badge.text == "Worktree" then
			return badge
		end
	end
	return nil
end
M.badgeOf = badgeOf

-- Moves the queue's selection to PR `n`: its worktree's card and badge are what the block then shows.
local function showPr(b: Block, n: number)
	b.event({ ev = "select", id = "layer.queue", item = "no_2fr_23" .. n })
end
M.showPr = showPr

-- The requests the window has sent to blocks' hosts, decoded, oldest first.
local function requestsSent(w: World): { any }
	local out: { any } = {}
	for _, e in w.window.events do
		if e.ev.act == "rpc" then
			table.insert(out, jsonDecode(e.ev.value))
		end
	end
	return out
end
M.requestsSent = requestsSent

-- Sends the block a request the way a window does: act "rpc", a JSON value holding the request's id and op.
local function request(b: Block, id: string, body: { [string]: any })
	body.id = id
	b.event({ ev = "action", act = "rpc", value = jsonEncode(body) })
end
M.request = request

-- What the block answered request `id`: its hidden `r<id>` node, decoded; nil when it keeps none.
local function answerOf(b: Block, id: string): any
	local view: any = b.view()
	local node = findKey(view.main, "r" .. id)
	return if node then jsonDecode(node.p.text) else nil
end
M.answerOf = answerOf

-- Saved prompts as kv keeps them: `filters` are the ids of the filters a prompt is offered under, none: every filter;
-- `key` is its shortcut in the queue.
local function promptOf(id: string, name: string, text: string, key: string?): { [string]: any }
	return { id = id, name = name, text = text, key = key }
end
M.promptOf = promptOf

-- Makes `list` the saved prompts.
local function savePrompts(w: World, list: { { [string]: any } })
	w.kv.put("prompts-prs", { version = 1, nextId = #list + 1, items = array(list) })
end
M.savePrompts = savePrompts

-- The pickers of saved prompts the agent flow opened.
local function promptPicks(w: World): { any }
	local out: { any } = {}
	for _, p in w.window.picks do
		if string.find(p.placeholder or "", "^Run on ") then
			table.insert(out, p)
		end
	end
	return out
end
M.promptPicks = promptPicks

-- A window whose Plotroom pane (a linked block opened in the checkout's src directory) lists o/r#5.
local function agentScene(w: World): (Scene, Block)
	local worktree = w.load("worktree") :: Worktree
	w.load("window")
	local s = scene(w, worktree, "o", "r", 5)
	return s, linkQueue(w, s)
end
M.agentScene = agentScene

local function always(): boolean
	return true
end
M.always = always

local function checkRun(name: string, status: string, conclusion: string?, startedAt: string?, extra: { [string]: any }?): { [string]: any }
	local node: { [string]: any } = { name = name, status = status, conclusion = conclusion, startedAt = startedAt }
	if extra then
		for k, v in extra do
			node[k] = v
		end
	end
	return node
end
M.checkRun = checkRun

export type SearchOut = { result: any, problem: any, spent: number?, calls: number }

local function runSearch(w: World, github: Github, shouldContinue: (() -> boolean)?): SearchOut
	local out: SearchOut = { result = nil, problem = nil, spent = nil, calls = 0 }
	github.search(nil, "is:open", shouldContinue or always, function(result, problem, spent)
		out.calls += 1
		out.result = result
		out.problem = problem
		out.spent = spent
	end)
	w.flush()
	return out
end
M.runSearch = runSearch

export type ChecksOut = { runs: any, total: number?, problem: any, calls: number }

local function runChecks(github: Github, shouldContinue: (() -> boolean)?, account: string?): ChecksOut
	local out: ChecksOut = { runs = nil, total = nil, problem = nil, calls = 0 }
	github.checks("o/r", 5, account, function(runs, total, problem)
		out.calls += 1
		out.runs, out.total, out.problem = runs, total, problem
	end, shouldContinue)
	return out
end
M.runChecks = runChecks

local function nodes(count: number): { any }
	local list: { any } = {}
	for i = 1, count do
		table.insert(list, checkRun("job " .. i, "COMPLETED", "SUCCESS", "2026-01-01T00:00:00Z", { id = "N" .. i }))
	end
	return list
end
M.nodes = nodes

-- How many acli calls of `kind` were made.
local function acliCount(acli: Acli, kind: string): number
	local n = 0
	for _, req in acli.requests do
		if req.kind == kind then
			n += 1
		end
	end
	return n
end
M.acliCount = acliCount

-- Helpers of the cases, grouped in one table; `asks.bk` holds those of the backend cases.
local asks = {}
M.asks = asks
asks.bk = {}

-- A checkout of o/r at /work/r whose origin is github.com/o/r.
function asks.bk.repo(w: World): Git
	local g = newGit(w, "/work/r")
	g.remotes.origin = { "https://github.com/o/r.git" }
	return g
end

export type HostScene = { git: Git, gh: Gh }

-- A checkout of o/r at /work/r whose origin is github.com/o/r, and `count` PRs for the active gh account, on the
-- fixture views.
local function hostScene(w: World, count: number?): HostScene
	w.load("host")
	local g = asks.bk.repo(w)
	local gh = newGh(w)
	gh.items.octocat = manyItems("o/r", count or 3)
	hx.configured(w)
	hx.fixtureViews(w)
	return { git = g, gh = gh }
end
M.hostScene = hostScene

-- The block of `pane` launched in /work/r, after its repository lookup and first search: its first row is selected.
local function openQueue(w: World, pane: number?): Block
	local b = w.open(pane or 1, { "/work/r" })
	w.flush()
	return b
end
M.openQueue = openQueue

-- Lets the cursor rest on the selected row for the time an automatic mark-seen waits for (core.SUMMARY_REST_MS).
function M.rest(w: World)
	w.advance(1000)
end

-- Forgets every saved checkout: opening the queue in /work/r saves that one.
local function forgetCheckouts(w: World)
	local store: any = w.kv.store
	store.checkouts = nil
end
M.forgetCheckouts = forgetCheckouts

-- Leaves PR `n` of o/r a worktree in the checkout of `hostScene`, as an earlier version of Plotroom made it: in the folder
-- the default format names, on branch plotroom/o/r/pr-<n> (not the PR's head branch) at `at` (sha("b") unless given), and
-- the ref its head was fetched into. Its path. Only git lists it: nothing else remembers it.
local function leaveWt(w: World, s: HostScene, n: number, at: string?): string
	local path, branch = "/wt/plotroom-o_r-pr-" .. n, "plotroom/o/r/pr-" .. n
	table.insert(s.git.worktrees, { path = path, branch = "refs/heads/" .. branch, head = at or sha("b"), locked = false })
	s.git.refs["refs/heads/" .. branch] = at or sha("b")
	s.git.refs["refs/plotroom-pr/o/r/pr-" .. n] = at or sha("b")
	w.fs.dirs[path] = true
	return path
end
M.leaveWt = leaveWt

-- Refreshes `b` as its `r` key does and lets everything that starts finish.
local function refreshNow(w: World, b: Block)
	b.typeText("r")
	w.flush()
end
M.refreshNow = refreshNow

local function requestsOf(gh: Gh, kind: string): { GhReq }
	local out: { GhReq } = {}
	for _, req in gh.requests do
		if req.kind == kind then
			table.insert(out, req)
		end
	end
	return out
end
M.requestsOf = requestsOf

-- Now's fixed GitHub searches, which every refresh sends (engine NOW_MINE, NOW_REVIEW, NOW_DISMISSED, NOW_ASSIGNED).
local NOW_QUERIES = { "is:open author:@me archived:false ", "is:open user-review-requested:@me draft:false archived:false ", "is:open reviewed-by:@me -author:@me draft:false archived:false ", "is:open assignee:@me archived:false " }

-- requestsOf without Now's fixed searches: what the views searched. A seed view with Now's query counts as Now's.
local function viewSearchesOf(gh: Gh, kind: string): { GhReq }
	local out: { GhReq } = {}
	for _, req in requestsOf(gh, kind) do
		local q = req.fields.q or ""
		local now = false
		for _, fixed in NOW_QUERIES do
			now = now or string.sub(q, 1, #fixed) == fixed
		end
		if not now then
			table.insert(out, req)
		end
	end
	return out
end
M.viewSearchesOf = viewSearchesOf

local function listed(b: Block): { string }
	local out: { string } = {}
	local order: any = pickerOf(b).order
	for _, id in order do
		table.insert(out, id)
	end
	return out
end
M.listed = listed

-- Clicks sidebar scope `id` of `b`.
local function pickScope(b: Block, id: string)
	b.event({ ev = "action", id = "layer.queue", act = "scope", value = id })
end
M.pickScope = pickScope

-- One row of the settings page by id.
local function rowIn(b: Block, id: string): any
	for _, section in prefsOf(b).sections do
		for _, row in section.rows do
			if row.id == id then
				return row
			end
		end
	end
	return nil
end
M.rowIn = rowIn

-- The section of the settings page that holds row `id`.
local function sectionIn(b: Block, id: string): any
	for _, section in prefsOf(b).sections do
		for _, row in section.rows do
			if row.id == id then
				return section
			end
		end
	end
	return nil
end
M.sectionIn = sectionIn

-- Opens Settings on `page` with its first row focused, as the command palette's Settings does (no key needed): Tab
-- walks the pages the block offers.
local function goToSettings(b: Block, page: string)
	if findKey(b.view().layer, "settings", "prefs") == nil then
		b.event({ ev = "action", id = "layer.queue", act = "queue", value = "settings" })
	end
	for _ = 1, #prefsOf(b).pages do
		if prefsOf(b).page == page then
			break
		end
		b.press("tab")
	end
	eq(prefsOf(b).page, page, "Settings has a " .. page .. " page")
	b.press("down")
end
M.goToSettings = goToSettings

-- Expands the view or prompt whose summary row is `row` ("vopen:<kind>:<id>" / "popen:<kind>:<id>", the kind being prs or issues), as its Edit button does.
local function expand(b: Block, row: string)
	b.event({ ev = "action", id = "layer.settings", act = "expand", value = row })
end
M.expand = expand

-- Presses `key` on the Keys row of action `id` ("" is Backspace, which removes the shortcut): the warning under the row
-- afterwards. The row captures one key: Enter starts it, the next key that types text is the shortcut at once. A refused
-- key leaves the capture open (the row's warning shows), and the next call presses another key.
local function bindKey(b: Block, id: string, key: string): string?
	local row = "key:" .. id
	if prefsOf(b).editing == nil then
		b.event({ ev = "select", id = "layer.settings", item = row })
		b.press("enter")
	end
	if key == "" then
		b.press("backspace")
	else
		b.typeText(key)
	end
	return rowIn(b, row).warning
end
M.bindKey = bindKey

-- The shortcut list overlay's rows under `node`: each one's keycap labels and its description.
local function helpEntries(node: any): { { caps: { string }, text: string } }
	local out: { { caps: { string }, text: string } } = {}
	local list: any = findKey(node, "keys")
	if list == nil then
		return out
	end
	for _, row in list.c do
		local caps: { string } = {}
		for _, cap in findKey(row, "caps").p.spans do
			local label: any = if type(cap) == "table" then cap.t else cap
			if type(label) == "string" and label ~= " " then
				table.insert(caps, label)
			end
		end
		table.insert(out, { caps = caps, text = findKey(row, "text").p.spans[1].t })
	end
	return out
end
M.helpEntries = helpEntries

-- The rows of a shortcut list overlay found under `node`: each one's key labels, joined by a space, and what it does.
local function helpRows(node: any): { { keys: string, text: string } }
	local out: { { keys: string, text: string } } = {}
	for _, entry in helpEntries(node) do
		table.insert(out, { keys = table.concat(entry.caps, " "), text = entry.text })
	end
	return out
end
M.helpRows = helpRows

-- The nodes under `node` whose look disagrees with what a click does there, as "path (kind, role)": a node with a
-- click action or an href must be Tern's `button` kind or wear render's link role, and no other node may (a button
-- that does nothing is miscued too). A `seg` (the key footer's status strip) and a selectable `card` (one with a
-- `selected` prop: a Board card, which draws its own hover and selection ring) are Tern's own clickable controls, so
-- they are neither. Hidden subtrees are skipped: Tern draws none of them (they are the links the window reads by key).
function hx.miscued(node: any): { string }
	local out: { string } = {}
	local function walk(n: any, path: string)
		if type(n) ~= "table" then
			return
		end
		local p: any = if type(n.p) == "table" then n.p else {}
		if p.hidden then
			return
		end
		local here = path .. "." .. tostring(p.key or n.k)
		local clicks = (type(p.actions) == "table" and p.actions.click ~= nil) or (type(p.href) == "string" and p.href ~= "")
		local own = n.k == "seg" or (n.k == "card" and type(p.selected) == "boolean")
		local disabled = n.k == "button" and p.disabled ~= nil
		if disabled or (not own and clicks ~= (n.k == "button" or p.role == "plotroom.link")) then
			table.insert(out, here .. " (" .. tostring(n.k) .. ", " .. tostring(p.role) .. (if disabled then ", disabled" else "") .. ")")
		end
		if type(n.c) == "table" then
			for _, kid in n.c do
				walk(kid, here)
			end
		end
	end
	walk(node, "")
	return out
end

-- What under `node` breaks DESIGN.md's Color Meaning Rule, as "<tone or style>: <text>": a tone other than the five
-- meaning colours (accent, error, success, pending, warning) or neutral ones (muted, neutral), a span style that colours
-- text outside those (num, ins, del, info, link), a button wearing a meaning colour, or a node of Tern's accent
-- (`variant = "primary"`) or red (`danger`) variant: danger is allowed once per confirm overlay (key `confirm`), on
-- its action, and nowhere else; primary never. Walks every table, so picker rows' badges and spans count as nodes do.
local MEANING_TONES = { accent = true, error = true, success = true, pending = true, warning = true }
local NEUTRAL_TONES = { muted = true, neutral = true }
local OFF_STYLES = { num = true, ins = true, del = true, info = true, link = true, user = true }
function hx.offPalette(node: any): { string }
	local out: { string } = {}
	local seen: { [any]: boolean } = {}
	-- `confirm`: the confirm overlay `n` sits in (counting its danger buttons), nil outside one.
	local function walk(n: any, confirm: { dangers: number }?)
		if type(n) ~= "table" or seen[n] then
			return
		end
		seen[n] = true
		local p: any = if type(n.p) == "table" then n.p else n
		local text = tostring(p.text or p.label or p.title or n.t or "")
		local tone = p.tone
		if type(tone) == "string" and not MEANING_TONES[tone] and not NEUTRAL_TONES[tone] then
			table.insert(out, tone .. ": " .. text)
		elseif type(tone) == "string" and MEANING_TONES[tone] and n.k == "button" then
			table.insert(out, "button " .. tone .. ": " .. text)
		end
		if type(n.k) == "string" then
			if n.k == "overlay" and p.key == "confirm" then
				confirm = { dangers = 0 }
			end
			if p.variant == "primary" then
				table.insert(out, "button primary: " .. text)
			elseif p.variant == "danger" and not confirm then
				table.insert(out, "button danger outside a confirm: " .. text)
			elseif p.variant == "danger" and confirm then
				confirm.dangers += 1
				if confirm.dangers > 1 then
					table.insert(out, "button danger twice: " .. text)
				end
			end
		end
		if type(n.t) == "string" and type(n.s) == "string" and OFF_STYLES[n.s] then
			table.insert(out, n.s .. ": " .. n.t)
		end
		if type(n.token) == "string" and (OFF_STYLES[n.token] or n.token == "error") then
			table.insert(out, "meter " .. n.token .. ": " .. tostring(n.label))
		end
		for _, v in n do
			walk(v, confirm)
		end
	end
	walk(node, nil)
	table.sort(out)
	return out
end

-- What block `b`'s published command palette (its hidden `main.palette` node) says now: the queue actions' ids in order
-- with their groups, keys, labels and details by id, the ids of the window commands that apply, with the group the
-- host gave each (nil: its own), and `next`, the window command the Next move runs (nil: none).
function hx.palette(w: World, b: Block): any
	w.flush()
	local a: any = jsonDecode(findKey(b.view().main, "palette").p.text)
	local out: any = { ids = {}, groups = {}, keys = {}, labels = {}, details = {}, commands = {}, commandGroups = {}, next = a.next }
	for _, q in a.queue do
		table.insert(out.ids, q.id)
		out.groups[q.id], out.keys[q.id], out.labels[q.id], out.details[q.id] = q.group, q.key, q.label, q.detail
	end
	for _, c in a.commands do
		table.insert(out.commands, c.id)
		out.commandGroups[c.id] = c.group
	end
	return out
end

-- The views saved under kv `key` as "<id> <name> · <integration> · <group>[ · <sort>]", in order.
function hx.viewRows(w: World, key: string): { string }
	local out: { string } = {}
	for _, v in w.kv.get(key).items do
		table.insert(out, v.id .. " " .. v.name .. " · " .. v.integration .. " · " .. v.group .. (if v.sort then " · " .. v.sort else ""))
	end
	return out
end

-- The prompt editor card of the Settings view; nil when no prompt's text is being edited.
local function editorCard(b: Block): any
	return findKey(b.view().layer, "prompt", "col")
end
M.editorCard = editorCard

-- Another live block `c`, its Settings open on the Views page with view prs:v1's form open, saves a rename of that view
-- after `logins` were written to the saved view: the other blocks reload the views and so learn the new logins.
local function loginsSavedBy(w: World, c: Block, logins: { string }, name: string)
	local store: any = w.kv.get("views-prs")
	store.items[1].logins = array(logins)
	w.kv.put("views-prs", store)
	c.press("enter")
	c.press("a", "c")
	c.typeText(name)
	c.press("enter")
end
M.loginsSavedBy = loginsSavedBy

-- A checkout of o/r at /work/r whose origin is github.com/o/r and whose remote serves its default branch at sha("b"),
-- with three issues for the active gh account, the newest first: #12 "Fix login" (labels bug and ui, assigned to ann and
-- bob), #13 closed as not planned and #14 closed as completed; on the fixture views.
local function issueHost(w: World): HostScene
	w.load("host")
	local g = asks.bk.repo(w)
	g.served["refs/heads/main"] = sha("b")
	g.defaultBranch = "main"
	local gh = newGh(w)
	gh.issueItems.octocat = {
		issueItem(12, "o/r", EPOCH - 60, { title = "Fix login", labels = array({ "bug", "ui" }), assignees = array({ "ann", "bob" }), comments = 3 }),
		issueItem(13, "o/r", EPOCH - 120, { title = "Add dark mode", state = "CLOSED", reason = "NOT_PLANNED" }),
		issueItem(14, "o/r", EPOCH - 180, { title = "Docs typo", author = "ann", state = "CLOSED", reason = "COMPLETED" }),
	}
	hx.configured(w)
	hx.fixtureViews(w)
	return { git = g, gh = gh }
end
M.issueHost = issueHost

-- The Plotroom block of `pane` launched in /work/r and restored on the first issue filter (`v1` of views-issues), after
-- its repository lookup and first search: its first row is selected.
local function openIssues(w: World, pane: number?): Block
	local b = w.open(pane or 1, { "/work/r" }, { version = 2, launchCwd = "/work/r", activeKind = "issues", activeViewId = "v1" })
	w.flush()
	return b
end
M.openIssues = openIssues

-- Leaves issue `n` of o/r a worktree in the checkout of `issueHost`, as `omp worktree add` does: in the folder the default
-- issue format names, on branch <n>-fix-login. Its path. Only git lists it.
local function leaveIssueWt(w: World, s: HostScene, n: number): string
	local path = "/wt/plotroom-o_r-issue-" .. n
	table.insert(s.git.worktrees, { path = path, branch = "refs/heads/" .. n .. "-fix-login", head = sha("b"), locked = false })
	w.fs.dirs[path] = true
	return path
end
M.leaveIssueWt = leaveIssueWt

-- A window whose pane 1 is the Plotroom block of `host` (default `issueHost`) on its first issue filter, linked: the window's requests
-- reach its host half, which runs git and omp, and the answers come back. The window reads the links the block's own
-- view keeps unseen.
local function issueWindow(w: World, host: ((World) -> HostScene)?): (HostScene, Block)
	local s = (host or issueHost)(w)
	w.load("window")
	local b = openIssues(w)
	w.link(b)
	cardSurface(w, b)
	return s, b
end
M.issueWindow = issueWindow

-- The Jira side of the issue filters: project ABC checked out at /work/r (its origin is on GitLab: a Jira project names
-- no repository) whose remote serves its default branch at sha("b"). acli is signed in to acme.atlassian.net and finds
-- under "Assigned to me" ABC-12 "Fix login" (In Progress, a High-priority Bug of Bob Ray, labelled ui) and ABC-13 "Old
-- bug" (Done), in that order, as the only issue filter; Now's Jira source (the open sprint's) finds the same two. A
-- Jira filter never searches through gh.
export type JiraScene = { git: Git, acli: Acli, gh: Gh }
local JIRA_ASSIGNED = "(assignee = currentUser() AND statusCategory != Done) ORDER BY priority DESC, updated DESC"
M.JIRA_ASSIGNED = JIRA_ASSIGNED
-- Now's Jira source while the site has sprints (the fake's default): the My sprint query, as acli is asked it.
local JIRA_NOW = "(assignee = currentUser() AND sprint in openSprints() AND statusCategory != Done AND hierarchyLevel < 1) ORDER BY priority DESC, updated DESC"
M.JIRA_NOW = JIRA_NOW

local function jiraHost(w: World): JiraScene
	w.load("host")
	local g = asks.bk.repo(w)
	g.served["refs/heads/main"] = sha("b")
	g.defaultBranch = "main"
	hx.configured(w)
	local acli = newAcli(w)
	acli.searches[JIRA_ASSIGNED] = {
		jiraItem("ABC-12", "Fix login", {
			status = { name = "In Progress", statusCategory = { key = "indeterminate" } },
			issuetype = { name = "Bug" },
			priority = { name = "High" },
			assignee = { displayName = "Bob Ray" },
			labels = array({ "ui" }),
		}),
		jiraItem("ABC-13", "Old bug", { status = { name = "Done", statusCategory = { key = "done" } } }),
	}
	acli.searches[JIRA_NOW] = acli.searches[JIRA_ASSIGNED]
	w.kv.put("checkouts", { ["o/r"] = "/work/r" })
	w.kv.put("jira-repos", { ABC = array({ "o/r" }) })
	w.kv.put("views-issues", {
		version = 1,
		nextId = 2,
		items = array({ { id = "v1", name = "Assigned to me", integration = "jira", query = "assignee = currentUser() AND statusCategory != Done", group = "none", prompts = array({}) } }),
	})
	return { git = g, acli = acli, gh = newGh(w) }
end
M.jiraHost = jiraHost

local function issueLink(kind: string, repo: string, ref: string): string
	return M.tokened("plotroom://issue/" .. kind .. "/" .. repo .. "/" .. ref)
end
M.issueLink = issueLink

-- The link of the card's button that runs saved prompt `id` on issue `repo`#`ref`.
local function issueRunLink(repo: string, ref: string, id: string): string
	return M.tokened("plotroom://issue/run/" .. repo .. "/" .. ref .. "/" .. id)
end
M.issueRunLink = issueRunLink

-- The worktree request a window sends once its chooseBase picker was answered with `base` (main): a new branch from it.
local function freshAsk(repo: string, ref: string, base: string?): { [string]: any }
	return { op = "issue", repo = repo, ref = ref, worktree = true, fresh = true, base = base or "main" }
end
M.freshAsk = freshAsk

-- A saved issue prompt as kv keeps it: `inWorktree` false runs it in the main checkout, nil leaves the field out.
local function issuePrompt(id: string, name: string, text: string, inWorktree: boolean?, key: string?): { [string]: any }
	local p = promptOf(id, name, text, key)
	p.worktree = inWorktree
	return p
end
M.issuePrompt = issuePrompt

-- Makes `list` the saved issue prompts.
local function saveIssuePrompts(w: World, list: { { [string]: any } })
	w.kv.put("prompts-issues", { version = 1, nextId = #list + 1, items = array(list) })
end
M.saveIssuePrompts = saveIssuePrompts

-- The link the selected row's card keeps unseen for button `id`; nil when it keeps none.
local function buttonLink(b: Block, id: string): string?
	local node: any = findKey(findKey(pickerNode(b), "buttons"), id)
	return if node then node.p.href else nil
end
M.buttonLink = buttonLink

-- A picker row's detail line as plain text: its strings and the text of its spans.
local function detailText(row: any): string
	local out: { string } = {}
	for _, part in row.detail do
		table.insert(out, if type(part) == "table" then part.t else part)
	end
	return table.concat(out)
end
M.detailText = detailText

-- The text of the selected item's fact `key` ("Author", "Assignees", "Stage", "Outcome", "Check", ...) in any part of
-- its preview (status, agent or facts); nil when it shows none.
local function factOf(b: Block, key: string): string?
	for _, part in { "stage", "agent", "facts" } do
		local facts: any = findKey(pickerNode(b), part, "kv")
		for _, item in if facts then facts.p.items else {} do
			if item.k == key then
				local out: { string } = {}
				if type(item.v) == "table" then
					for _, span in item.v do
						table.insert(out, if type(span) == "table" then span.t else span)
					end
				else
					table.insert(out, item.v)
				end
				return table.concat(out)
			end
		end
	end
	return nil
end
M.factOf = factOf

-- Types `text` over what text row `row` of Settings holds and presses Enter: the warning under the row afterwards. A
-- refused value leaves the edit open, and the next call for the same row types over its draft.
function hx.save(b: Block, row: string, text: string): string?
	local editing = prefsOf(b).editing
	if editing ~= nil and editing.row ~= row then
		b.press("escape")
		editing = nil
	end
	if editing == nil then
		b.event({ ev = "select", id = "layer.settings", item = row })
		b.press("enter")
	end
	b.press("a", "c")
	b.press("backspace")
	b.typeText(text)
	b.press("enter")
	return rowIn(b, row).warning
end

-- Resets text row `row` of Settings, as its Reset button does: the warning under the row afterwards.
function hx.reset(b: Block, row: string): string?
	b.event({ ev = "change", id = "layer.settings", item = row })
	return rowIn(b, row).warning
end

-- The answer of block `b` to request `body` once everything it started has run.
function hx.ask(w: World, b: Block, id: string, body: { [string]: any }): any
	request(b, id, body)
	w.flush()
	return answerOf(b, id)
end

-- The picker rows of `b` whose item a tab works in (the preview's In tab chip, Go to tab), as their ids in list order.
function hx.inTab(w: World, b: Block): { string }
	local engine: any = w.load("host/engine")
	local open = engine.openItems(b.state())
	local ids: { [string]: boolean } = {}
	for key in open do
		ids[engine.pickerId("n", key)] = true
	end
	local out: { string } = {}
	for _, item in pickerOf(b).items do
		if ids[item.id] then
			table.insert(out, item.id)
		end
	end
	return out
end

-- The branch the selected issue's preview says a new worktree would make; nil when it shows none.
function hx.branchRow(b: Block): string?
	local node: any = findKey(pickerNode(b), "branch")
	return if node then findKey(node, "v").p.spans[1].t else nil
end

-- Serves pull request `n` of o/r (head branch `branch` at sha("c")) to gh and git, and returns the entry gh lists it
-- under for an issue it is linked to; `live` false is a pull request whose head branch was deleted.
function hx.linkedPr(s: HostScene, n: number, title: string, branch: string, live: boolean): { [string]: any }
	s.gh.meta["o/r#" .. n] = { base = "o/r", sha = sha("c"), ref = branch, headRepo = "o/r", headOwner = "o", state = "open", baseRef = "main", title = title, author = "ann" }
	s.git.served["refs/pull/" .. n .. "/head"] = sha("c")
	if live then
		s.git.served["refs/heads/" .. branch] = sha("c")
	end
	return { number = n, title = title, head = branch, branch = if live then branch else NULL, base = "o/r" }
end

-- `program` ("gh" | "acli") is not installed while the returned switch's `missing` holds: every spawn of it fails to
-- start, whatever a model of it would answer.
function hx.uninstalled(w: World, program: string): { missing: boolean }
	local switch = { missing = true }
	w.respond(function(call: Call): Reply?
		if switch.missing and call.argv[1] == program then
			return { raise = "spawn " .. program .. ": no such file or directory" }
		end
		return nil
	end)
	return switch
end

-- The ids of the pages Settings offers, in order.
function hx.pages(b: Block): { string }
	local out: { string } = {}
	for _, p in prefsOf(b).pages do
		table.insert(out, p.id)
	end
	return out
end

-- The ids of the rows of the Settings page shown, in order.
function hx.rows(b: Block): { string }
	local out: { string } = {}
	for _, section in prefsOf(b).sections do
		for _, r in section.rows do
			table.insert(out, r.id)
		end
	end
	return out
end

asks.protocol = tostring(require("../rpc").PROTOCOL) -- what host/render's `main.rpc` node says: read from rpc, never typed here

-- The requests the window sent to blocks' hosts so far, decoded, without their ids.
function asks.sent(w: World): { any }
	local out: { any } = {}
	for _, q in requestsSent(w) do
		local copy: { [string]: any } = {}
		for k, v in q do
			if k ~= "id" then
				copy[k] = v
			end
		end
		table.insert(out, copy)
	end
	return out
end

-- The `issue` request of a window asking for a worktree of `ref` in `repo`, with what the user settled on top of it.
function asks.issue(repo: string, ref: string, settled: { [string]: any }?): { [string]: any }
	local q: { [string]: any } = { op = "issue", repo = repo, ref = ref, worktree = true, users = false }
	local extra: { [string]: any } = settled or {}
	for k, v in extra do
		q[k] = v
	end
	return q
end

-- A picker's rows as "label — detail @ group", in the order shown; a row without a detail or a group leaves that out.
function asks.rows(pick: any): { string }
	local out: { string } = {}
	for _, item in pick.items do
		table.insert(out, item.label .. (if item.detail then " — " .. item.detail else "") .. (if item.group then " @ " .. item.group else ""))
	end
	return out
end

-- How many toasts read exactly `text`.
function asks.toasted(w: World, text: string): number
	local n = 0
	for _, t in w.toasts do
		if t.text == text then
			n += 1
		end
	end
	return n
end

-- Pull request `n` of o/r titled `title` on its same-repository head branch `branch`, which gh and the remote both serve
-- at sha(`c`); the entry an issue's linked pull requests list holds for it.
function asks.pr(s: HostScene, n: number, title: string, branch: string, c: string): { [string]: any }
	s.gh.meta["o/r#" .. n] = { base = "o/r", sha = sha(c), ref = branch, headRepo = "o/r", headOwner = "o", state = "open", baseRef = "main", title = title, author = "ann" }
	s.git.served["refs/pull/" .. n .. "/head"] = sha(c)
	s.git.served["refs/heads/" .. branch] = sha(c)
	return { number = n, title = title, head = branch, branch = branch, base = "o/r" }
end

-- A window on the issue filter whose issue #12 is linked to pull requests #7 (branch fix-login), #9 (fix-login-mobile) and
-- #3, whose branch is gone.
function asks.several(w: World): (HostScene, Block)
	local s, b = issueWindow(w)
	s.gh.linked["o/r#12"] = array({
		asks.pr(s, 7, "Fix login", "fix-login", "c"),
		asks.pr(s, 9, "Fix login on mobile", "fix-login-mobile", "d"),
		{ number = 3, title = "First try", head = "old-try", branch = NULL, base = "o/r" },
	})
	return s, b
end

-- A gh whose every non-read command (kind "other": issue edit, pr create, run view/rerun) goes to `answer` by its argv
-- joined by spaces; a line it does not model fails. `seen` lists those lines in order.
function asks.bk.gh(w: World, answer: (string) -> Reply?): (Gh, { string })
	local gh = newGh(w)
	local seen: { string } = {}
	gh.override = function(req: GhReq): Reply?
		if req.kind ~= "other" then
			return nil
		end
		local line = table.concat(req.call.argv, " ")
		table.insert(seen, line)
		return answer(line) or { status = 1, stderr = "gh: not modelled\n" }
	end
	return gh, seen
end

-- Runs a write that answers done(problem) and returns the one problem (nil: success); never synchronous, answers once.
function asks.bk.once(w: World, start: ((any) -> ()) -> ()): any
	local calls: number, got: any = 0, nil
	start(function(p: any)
		calls += 1
		got = p
	end)
	eq(calls, 0, "never synchronous")
	w.flush()
	eq(calls, 1, "answers once")
	return got
end

-- "kind:repo:number" of a parsed item link; "nil" when refused.
function asks.bk.brief(p: any): string
	return if p then p.kind .. ":" .. p.repo .. ":" .. p.number else "nil"
end

-- Adds a linked worktree at `path` on `branch` (nil: detached) at `head` (sha("b")); its folder exists unless `gone`.
function asks.bk.tree(w: World, g: Git, path: string, branch: string?, head: string?, extra: { locked: boolean?, prunable: boolean?, gone: boolean? }?)
	local at = head or sha("b")
	local x: { locked: boolean?, prunable: boolean?, gone: boolean? } = extra or {}
	table.insert(g.worktrees, { path = path, branch = if branch then "refs/heads/" .. branch else nil, head = at, locked = x.locked == true, prunable = x.prunable })
	if branch then
		g.refs["refs/heads/" .. branch] = at
	end
	if not x.gone then
		w.fs.dirs[path] = true
	end
end

-- Runs an async worktree call and returns its one answer packed ({ [1], [2], [3], n }).
function asks.bk.pack(w: World, start: ((...any) -> ()) -> ()): any
	local calls: number, got: any = 0, nil
	start(function(...: any)
		calls += 1
		got = table.pack(...)
	end)
	eq(calls, 0, "never synchronous")
	w.flush()
	eq(calls, 1, "answers once")
	return got
end

-- The inventory scene: a main checkout and one worktree of each kind.
function asks.bk.inventoryRepo(w: World): Git
	local g = asks.bk.repo(w)
	asks.bk.tree(w, g, "/wt/pr5", "feature")
	g.notes["branch.feature.plotroompr"] = "5"
	g.notes["branch.feature.plotroomrepo"] = "o/r"
	asks.bk.tree(w, g, "/wt/lk", "lk", nil, { locked = true })
	asks.bk.tree(w, g, "/wt/gone", "gn", nil, { gone = true })
	asks.bk.tree(w, g, "/wt/prune", "pr", nil, { prunable = true })
	asks.bk.tree(w, g, "/wt/det", nil, sha("d"))
	asks.bk.tree(w, g, "/wt/issue", "abc-1")
	g.notes["branch.abc-1.plotroomkey"] = "ABC-1"
	g.notes["branch.abc-1.plotroomrepo"] = "o/r"
	asks.bk.tree(w, g, "/wt/foreign", "fx")
	g.notes["branch.fx.plotroomkey"] = "Z-9"
	g.notes["branch.fx.plotroomrepo"] = "x/y"
	return g
end

-- A checkout with the worktree /wt/x on my-feat at sha("c"), two commits over main, which the remote serves at sha("1").
function asks.bk.drafted(w: World): Git
	local g = asks.bk.repo(w)
	asks.bk.tree(w, g, "/wt/x", "my-feat", sha("c"))
	g.served["refs/heads/main"] = sha("1")
	g.counts[sha("c")] = 2
	return g
end

-- Helpers hang on `asks.hx`, grouping those of the host workflow cases: triage, sorts, agent status, item mutations,
-- draft pull requests, the Worktrees list, export and import, open by URL.
asks.hx = {}
asks.hx.seq = 0

-- The text of the first badge of picker row `id` that is one of `names`; "-" when it wears none.
function asks.hx.badge(b: Block, id: string, names: { string }): string
	for _, row in pickerOf(b).items do
		if row.id == id then
			for _, badge in row.badges or {} do
				if table.find(names, badge.text) then
					return badge.text
				end
			end
		end
	end
	return "-"
end

-- The triage mark (New, Changed, Snoozed) of row `id`, "-" for none.
function asks.hx.mark(b: Block, id: string): string
	return asks.hx.badge(b, id, { "New", "Changed", "Snoozed" })
end

-- The agent badge of row `id`, "-" for none: the stage says a working or waiting agent (unless the item is merged or
-- closed: then its own badge does).
function asks.hx.agent(b: Block, id: string): string
	return asks.hx.badge(b, id, { "Agent working", "Needs you", "Working", "Needs input", "Idle", "Exited" })
end

-- The stage of row `id`: its first badge, "-" without one.
function asks.hx.stage(b: Block, id: string): string
	for _, row in pickerOf(b).items do
		if row.id == id and row.badges then
			return row.badges[1].text
		end
	end
	return "-"
end

-- The triage mark of every listed row, in the order listed.
function asks.hx.marks(b: Block): { string }
	local out: { string } = {}
	for _, id in listed(b) do
		table.insert(out, asks.hx.mark(b, id))
	end
	return out
end

-- The keys of a table, sorted.
function asks.hx.keys(t: any): { string }
	local out: { string } = {}
	for k in t do
		table.insert(out, k)
	end
	table.sort(out)
	return out
end

-- The window's `agent-status` report: a state as a string, or the whole row ({ state, action?, branch?, title? }).
function asks.hx.agents(b: Block, map: { [string]: any })
	local sent: { [string]: any } = {}
	for k, v in map do
		sent[k] = if type(v) == "string" then { state = v } else v
	end
	b.event({ ev = "action", act = "agent-status", value = jsonEncode(sent) })
end

-- Sends the block a request as the window does and returns its answer once everything it started has finished.
function asks.hx.ask(w: World, b: Block, body: { [string]: any }): any
	asks.hx.seq += 1
	return hx.ask(w, b, "h" .. asks.hx.seq, body)
end

-- Chooses the action of block `b`'s plan Confirm overlay with `token` (as its button does, the plan's own token): what
-- the block toasted of it once everything has run, as {ok, message, url} or {problem}; {} when it toasted nothing.
function asks.hx.commit(w: World, b: Block, token: any): any
	local from = #w.toasts
	b.event({ ev = "action", act = "plan-commit", value = token })
	w.flush()
	local t = if #w.toasts > from then w.toasts[#w.toasts] else nil
	if not t then
		return {}
	elseif t.level == "success" then
		return { ok = true, message = t.text, url = t.sub }
	end
	return { problem = t.sub or t.text }
end

-- Makes gh answer every command no model reads (issue edit, pr create, run view and rerun) and returns the command
-- lines it was given, in order; `answer` may reply to a line, anything else gets an empty success.
function asks.hx.writes(gh: Gh, answer: ((string) -> Reply?)?): { string }
	local seen: { string } = {}
	if gh.tokens.octocat == nil then
		gh.tokens.octocat = "tok-octocat" -- the concrete account every plan names has a token, as a signed-in one does
	end
	gh.override = function(req: GhReq): Reply?
		if req.kind ~= "other" then
			return nil
		end
		local line = table.concat(req.call.argv, " ")
		table.insert(seen, line)
		return (if answer then answer(line) else nil) or { stdout = "" }
	end
	return seen
end

-- The option values of a choice row of the settings page.
function asks.hx.options(b: Block, row: string): { string }
	local out: { string } = {}
	for _, o in rowIn(b, row).control.options do
		table.insert(out, o.value)
	end
	return out
end

-- A checkout of o/r at /work/r whose issue 12 has a worktree on 12-fix-login two commits over a main the remote serves at
-- sha("1"); the issue filter is saved.
function asks.hx.draftScene(w: World): (HostScene, any)
	local s = issueHost(w)
	leaveIssueWt(w, s, 12)
	local tree: any = s.git.worktrees[#s.git.worktrees]
	tree.head = sha("c")
	s.git.refs["refs/heads/12-fix-login"] = sha("c")
	s.git.served["refs/heads/main"] = sha("1")
	s.git.counts[sha("c")] = 2
	w.kv.put("checkouts", { ["o/r"] = "/work/r" })
	return s, tree
end

-- The Worktrees table (render's boardView), nil when the block shows none.
function asks.hx.table(b: Block): any
	return findKey(findKey(pickerNode(b), "worktrees", "row"), "table", "table")
end

-- The name "repo/branch" of Worktrees table row `row`, found in the block's board by the folder its Path cell names.
local function nameOf(b: Block, row: any): string
	local path: string = row.cells.path.title
	for _, r in b.state().board.rows do
		if r.path == path then
			return r.repo .. "/" .. (r.branch or "(detached)")
		end
	end
	error("no board row at " .. path, 2)
end

-- The Worktrees table's rows as "repo/branch", in the order listed.
function asks.hx.board(b: Block): { string }
	local out: { string } = {}
	for _, row in asks.hx.table(b).p.rows do
		table.insert(out, nameOf(b, row))
	end
	return out
end

-- The Worktrees table row `name` ("o/r/feature").
function asks.hx.rowItem(b: Block, name: string): any
	for _, row in asks.hx.table(b).p.rows do
		if nameOf(b, row) == name then
			return row
		end
	end
	error("no board row " .. name, 2)
end

-- The id of the Worktrees table row `name`.
function asks.hx.rowId(b: Block, name: string): string
	return asks.hx.rowItem(b, name).id
end

-- The id of the Worktrees table's selected row (nil with none).
function asks.hx.chosen(b: Block): string?
	local t = asks.hx.table(b)
	return if t then t.p.selected else nil
end

-- A click (`ev` "select", the default) or double click ("activate") on the Worktrees table row `name`.
function asks.hx.pick(b: Block, name: string, ev: string?)
	b.event({ ev = ev or "select", id = "layer.queue.worktrees.list.table", item = asks.hx.rowId(b, name) })
end

-- The words of the Status cell of the Worktrees table row `name`, joined by commas.
function asks.hx.badges(b: Block, name: string): string
	local cell = asks.hx.rowItem(b, name).cells.status
	return (string.gsub(cell.text[1].t, " · ", ","))
end

-- Two saved checkouts, o/r at /work/r (main, /wt/pr5 on feature for pull request 5, a locked /wt/lk) and x/y at /work/y
-- (main, /wt/yb on yb for pull request 7). The block is launched in o/r: the board must list x/y as well.
function asks.hx.boardScene(w: World): (HostScene, Git)
	local s = hostScene(w, 3)
	w.kv.put("checkouts", { ["o/r"] = "/work/r", ["x/y"] = "/work/y" })
	asks.bk.tree(w, s.git, "/wt/pr5", "feature")
	s.git.notes["branch.feature.plotroompr"] = "5"
	s.git.notes["branch.feature.plotroomrepo"] = "o/r"
	asks.bk.tree(w, s.git, "/wt/lk", "lk", nil, { locked = true })
	local y = newGit(w, "/work/y")
	y.remotes.origin = { "https://github.com/x/y.git" }
	asks.bk.tree(w, y, "/wt/yb", "yb")
	y.notes["branch.yb.plotroompr"] = "7"
	y.notes["branch.yb.plotroomrepo"] = "x/y"
	return s, y
end


return M
