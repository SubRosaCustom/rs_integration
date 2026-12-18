-- Remote server console for SRC clients: mirrors Lua print output to permitted
-- clients and runs their input through the ConsoleInput hook, like the real console.
local json = require("main.json")
local log = require("main.src.log")
local network_session = require("main.src.network_session")

local server_console = {}

local HISTORY_BYTES = 64 * 1024
local MAX_INPUT_BYTES = 1024
local MAX_PENDING_BYTES = 256 * 1024
local MAX_CHUNK_BYTES = 16 * 1024
local MAX_FLUSH_BYTES = 32 * 1024
local MAX_SUGGESTIONS = 8
local MAX_SUGGESTION_TEXT = 200
-- a Tab runs command autoComplete callbacks, some of which scan every account
local MIN_TAB_INTERVAL = 0.1

-- head-indexed queues so trimming the oldest entry is O(1)
local function queue_new()
	return { first = 1, last = 0, bytes = 0, }
end

local function queue_push(queue, text)
	queue.last = queue.last + 1
	queue[queue.last] = text
	queue.bytes = queue.bytes + #text
end

local function queue_pop(queue)
	local text = queue[queue.first]
	queue[queue.first] = nil
	queue.first = queue.first + 1
	queue.bytes = queue.bytes - #text
	return text
end

local function queue_count(queue)
	return queue.last - queue.first + 1
end

-- in the server working directory, beside RosaServerCore's admin-persistence.json
server_console.GRANTS_PATH = "remoteConsole.json"

-- grants are keyed by phone number string; nothing else (admin, moderator) implies access
local function load_grants()
	local file = io.open(server_console.GRANTS_PATH, "rb")
	if not file then
		return {}
	end
	local text = file:read("*a")
	file:close()
	local decoded = json.decode(text)
	assert(type(decoded) == "table" and type(decoded.phoneNumbers) == "table",
		string.format("%s must contain a phoneNumbers list", server_console.GRANTS_PATH))
	local grants = {}
	for _, phone_number in ipairs(decoded.phoneNumbers) do
		grants[tostring(phone_number)] = true
	end
	return grants
end

local function save_grants(grants)
	local phone_numbers = {}
	for phone_number in pairs(grants) do
		phone_numbers[#phone_numbers + 1] = tonumber(phone_number)
	end
	table.sort(phone_numbers)
	-- write then rename, so a crash mid-write cannot leave a corrupt grant file
	local temporary_path = server_console.GRANTS_PATH .. ".tmp"
	local file = assert(io.open(temporary_path, "wb"),
		string.format("failed to open %s", temporary_path))
	assert(file:write(json.encode({ phoneNumbers = phone_numbers, })))
	assert(file:close())
	assert(os.rename(temporary_path, server_console.GRANTS_PATH))
end

function server_console.is_granted(state, phone_number)
	return state.console_grants[tostring(phone_number)] == true
end

---Grants or revokes remote console access for a phone number and persists it.
---@return boolean granted The new grant state.
function server_console.set_granted(state, phone_number, granted)
	state.console_grants[tostring(phone_number)] = granted or nil
	save_grants(state.console_grants)
	return granted
end

function server_console.access(state, player)
	-- off by default: a grant gives host-level access, so the operator must opt in
	local granted = state.config.enableRemoteConsole == true and server_console.is_granted(state, player.phoneNumber)
	return granted, granted
end

local function append_pending(subscriber, text)
	local pending = subscriber.pending
	queue_push(pending, text)
	while pending.bytes > MAX_PENDING_BYTES and queue_count(pending) > 1 do
		queue_pop(pending)
		subscriber.dropped = true
	end
end

local function append_history(state, subscriber)
	local history = state.console_history
	for i = history.first, history.last do
		append_pending(subscriber, history[i])
	end
end

local function capture(state, text)
	if text == "" then
		return
	end
	local history = state.console_history
	queue_push(history, text)
	while history.bytes > HISTORY_BYTES and queue_count(history) > 1 do
		queue_pop(history)
	end
	for _, subscriber in pairs(state.console_subscribers) do
		if subscriber.can_read then
			append_pending(subscriber, text)
		end
	end
end

local function send_access(state, connection, subscriber)
	network_session.enqueue_frame(state, connection, "CONSOLE_ACCESS", {
		canRead = subscriber.can_read,
		canWrite = subscriber.can_write,
	})
end

local function flush(state, connection, subscriber)
	local pending = subscriber.pending
	if subscriber.dropped then
		subscriber.dropped = false
		local notice = "\27[33m[console output dropped: client fell behind]\27[0m\n"
		pending.first = pending.first - 1
		pending[pending.first] = notice
		pending.bytes = pending.bytes + #notice
	end
	local sent = 0
	while queue_count(pending) > 0 and sent < MAX_FLUSH_BYTES do
		local parts, size = {}, 0
		while queue_count(pending) > 0 and (size == 0 or size + #pending[pending.first] <= MAX_CHUNK_BYTES) do
			local text = queue_pop(pending)
			-- a single oversized line goes out alone, cut to one chunk
			if #text > MAX_CHUNK_BYTES then
				text = text:sub(1, MAX_CHUNK_BYTES - 1) .. "\n"
			end
			parts[#parts + 1] = text
			size = size + #text
		end
		network_session.enqueue_frame(state, connection, "CONSOLE_OUTPUT", {text = table.concat(parts)})
		sent = sent + size
	end
end

-- rs_utils copies everything written to stdout (Lua print, Lua errors, engine
-- and RosaServer messages); text is nil when that capture is unavailable
local function drain_native()
	local native = rawget(_G, "srcIntegrationNative")
	local drain = native and native.drainConsoleOutput
	if not drain then
		return nil, 0
	end
	local text, dropped = drain()
	-- rs_utils builds before the two-value return gave one {text, dropped} table
	if type(text) == "table" then
		return text.text, text.dropped
	end
	return text, dropped or 0
end

local function tick(state, network)
	if state.console_native then
		local text, dropped = drain_native()
		if dropped > 0 then
			capture(state, string.format("\27[33m[%d bytes of console output dropped]\27[0m\n", dropped))
		end
		if text then
			capture(state, text)
		end
	end
	for connection, subscriber in pairs(state.console_subscribers) do
		local player = network.get_connection_player(state, connection)
		if not connection.is_open or not player or not player.isActive then
			state.console_subscribers[connection] = nil
		else
			local can_read, can_write = server_console.access(state, player)
			if can_read ~= subscriber.can_read or can_write ~= subscriber.can_write then
				if can_read and not subscriber.can_read then
					append_history(state, subscriber)
				elseif not can_read then
					subscriber.pending = queue_new()
				end
				subscriber.can_read, subscriber.can_write = can_read, can_write
				send_access(state, connection, subscriber)
			end
			if subscriber.can_read then
				flush(state, connection, subscriber)
			end
		end
	end
end

local function on_subscribe(state, network, connection, open)
	local player = network.get_connection_player(state, connection)
	if not player or not player.isActive then
		return
	end
	if open ~= true then
		state.console_subscribers[connection] = nil
		return
	end
	local can_read, can_write = server_console.access(state, player)
	local subscriber = {
		pending = queue_new(),
		last_tab = -math.huge,
		can_read = can_read,
		can_write = can_write,
	}
	state.console_subscribers[connection] = subscriber
	if can_read then
		append_history(state, subscriber)
	end
	send_access(state, connection, subscriber)
end

local refused_input_warnings = {}

-- player names and input must not carry terminal escapes: ESC[2K\r could erase the attribution line
local function sanitize(text)
	return (tostring(text):gsub("%c", ""))
end

local function on_input(state, network, connection, line)
	local player = network.get_connection_player(state, connection)
	local subscriber = state.console_subscribers[connection]
	if not player or not player.isActive or not subscriber or type(line) ~= "string" then
		return
	end
	local _, can_write = server_console.access(state, player)
	if not can_write then
		-- any SRC client can send this event; limit the log so spam can't flood the console
		log.warn_limited(refused_input_warnings, "refused", "console input refused for %s (%s)",
			sanitize(player.name), tostring(player.phoneNumber))
		return
	end
	line = sanitize(line:sub(1, MAX_INPUT_BYTES))
	if line == "" then
		return
	end
	print(string.format("\27[36m[SRC console] %s (%s):\27[0m %s", sanitize(player.name), tostring(player.phoneNumber), line))
	hook.run("ConsoleInput", line)
end

-- RosaServerCore treats the leading / of a command name as optional
local function name_starts_with(name, beginning)
	if name:sub(1, #beginning) == beginning then
		return true
	end
	return name:sub(1, 1) == "/" and name:sub(2, #beginning + 1) == beginning
end

local function clip(text)
	if type(text) ~= "string" then
		return nil
	end
	return sanitize(text:sub(1, MAX_SUGGESTION_TEXT))
end

-- prefix matches on the first word; once arguments follow, only the command that
-- hook.autoCompleteCommand picks, so the client can show its usage
local function suggest(line)
	local word, rest = line:match("^%s*(%S*)(.*)$")
	if word == "" then
		return {}
	end
	if rest ~= "" then
		local name, command = hook.autoCompleteCommand(word)
		if not name then
			return {}
		end
		return { { name = clip(name), usage = clip(command.usage), info = clip(command.info), }, }
	end
	local matches = {}
	for _, plugin in pairs(hook.plugins) do
		if plugin.isEnabled then
			for name, command in pairs(plugin.commands) do
				local matched = name_starts_with(name, word)
				if not matched and type(command.alias) == "table" then
					for _, alias in ipairs(command.alias) do
						if name_starts_with(alias, word) then
							matched = true
							break
						end
					end
				end
				if matched then
					matches[#matches + 1] = { name = clip(name), usage = clip(command.usage), info = clip(command.info), }
				end
			end
		end
	end
	table.sort(matches, function(a, b)
		return a.name < b.name
	end)
	for i = #matches, MAX_SUGGESTIONS + 1, -1 do
		matches[i] = nil
	end
	return matches
end

local completion_warnings = {}

local function clock()
	local real_clock = os.realClock
	return real_clock and real_clock() or os.clock()
end

-- always replies, so the client never waits on a request; line is set only for a Tab
local function on_complete(state, network, connection, id, line, tab)
	local player = network.get_connection_player(state, connection)
	local subscriber = state.console_subscribers[connection]
	if not player or not player.isActive or not subscriber or type(line) ~= "string" then
		return
	end
	local reply = { id = tonumber(id) or 0, suggestions = {}, }
	local _, can_write = server_console.access(state, player)
	if can_write then
		line = sanitize(line:sub(1, MAX_INPUT_BYTES))
		-- command autoComplete callbacks use Lua patterns, so odd input can raise
		local ok, result = pcall(suggest, line)
		if ok then
			reply.suggestions = result
		else
			log.warn_limited(completion_warnings, "suggest", "console suggestions failed: %s", tostring(result))
		end
		local now = clock()
		if tab == true and now - subscriber.last_tab >= MIN_TAB_INTERVAL then
			subscriber.last_tab = now
			local data = { response = line, }
			local completed, err = pcall(hook.run, "ConsoleAutoComplete", data)
			if completed and type(data.response) == "string" then
				reply.line = sanitize(data.response:sub(1, MAX_INPUT_BYTES))
			elseif not completed then
				log.warn_limited(completion_warnings, "tab", "console autocomplete failed: %s", tostring(err))
			end
		end
	end
	network_session.enqueue_frame(state, connection, "CONSOLE_COMPLETION", reply)
end

function server_console.install(state, network)
	state.console_history = state.console_history or queue_new()
	state.console_grants = state.console_grants or load_grants()
	state.console_subscribers = state.console_subscribers or {}

	local text = drain_native()
	state.console_native = text ~= nil
	if text then
		capture(state, text)
	elseif not state.console_original_print then
		-- without rs_utils capture only Lua print is mirrored; RosaServer joins arguments with tabs
		log.warn("rs_utils console capture unavailable; mirroring Lua print only")
		state.console_original_print = print
		_G.print = function(...)
			state.console_original_print(...)
			local parts = {}
			for i = 1, select("#", ...) do
				parts[i] = tostring((select(i, ...)))
			end
			state.console_capture(table.concat(parts, "\t") .. "\n")
		end
	end

	-- hooks and event callbacks can't be unregistered, so they call through state
	state.console_capture = function(text)
		capture(state, text)
	end
	state.console_tick = function()
		tick(state, network)
	end
	state.console_subscribe = function(connection, open)
		on_subscribe(state, network, connection, open)
	end
	state.console_input = function(connection, line)
		on_input(state, network, connection, line)
	end
	state.console_complete = function(connection, id, line, tab)
		on_complete(state, network, connection, id, line, tab)
	end

	-- CONSOLE_SUBSCRIBE, CONSOLE_INPUT and CONSOLE_COMPLETE frames reach the
	-- state.console_* callbacks through network_handshake
	if not state.console_registered then
		state.console_registered = true
		hook.add("Logic", "main.src.console", function()
			state.console_tick()
		end)
	end
end

return server_console
