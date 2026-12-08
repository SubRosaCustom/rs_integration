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
	local granted = server_console.is_granted(state, player.phoneNumber)
	return granted, granted
end

local function append_pending(subscriber, text)
	local pending = subscriber.pending
	pending[#pending + 1] = text
	subscriber.pending_bytes = subscriber.pending_bytes + #text
	while subscriber.pending_bytes > MAX_PENDING_BYTES and #pending > 1 do
		subscriber.pending_bytes = subscriber.pending_bytes - #table.remove(pending, 1)
		subscriber.dropped = true
	end
end

local function capture(state, text)
	if text == "" then
		return
	end
	local history = state.console_history
	history[#history + 1] = text
	state.console_history_bytes = state.console_history_bytes + #text
	while state.console_history_bytes > HISTORY_BYTES and #history > 1 do
		state.console_history_bytes = state.console_history_bytes - #table.remove(history, 1)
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
	if subscriber.dropped then
		subscriber.dropped = false
		table.insert(subscriber.pending, 1, "\27[33m[console output dropped: client fell behind]\27[0m\n")
	end
	local sent = 0
	while #subscriber.pending > 0 and sent < MAX_FLUSH_BYTES do
		local parts, size = {}, 0
		while #subscriber.pending > 0 and (size == 0 or size + #subscriber.pending[1] <= MAX_CHUNK_BYTES) do
			local text = table.remove(subscriber.pending, 1)
			-- a single oversized line goes out alone, cut to one chunk
			if #text > MAX_CHUNK_BYTES then
				text = text:sub(1, MAX_CHUNK_BYTES - 1) .. "\n"
			end
			parts[#parts + 1] = text
			size = size + #text
		end
		subscriber.pending_bytes = math.max(0, subscriber.pending_bytes - size)
		network_session.enqueue_frame(state, connection, "CONSOLE_OUTPUT", {text = table.concat(parts)})
		sent = sent + size
	end
end

-- rs_utils copies everything written to stdout (Lua print, Lua errors, engine
-- and RosaServer messages); nil when that capture is unavailable
local function drain_native()
	local native = rawget(_G, "srcIntegrationNative")
	local drain = native and native.drainConsoleOutput
	return drain and drain()
end

local function tick(state, network)
	if state.console_native then
		local output = drain_native()
		if output then
			if output.dropped > 0 then
				capture(state, string.format("\27[33m[%d bytes of console output dropped]\27[0m\n", output.dropped))
			end
			capture(state, output.text)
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
					for _, text in ipairs(state.console_history) do
						append_pending(subscriber, text)
					end
				elseif not can_read then
					subscriber.pending, subscriber.pending_bytes = {}, 0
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
		pending = {},
		pending_bytes = 0,
		can_read = can_read,
		can_write = can_write,
	}
	state.console_subscribers[connection] = subscriber
	if can_read then
		for _, text in ipairs(state.console_history) do
			append_pending(subscriber, text)
		end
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

function server_console.install(state, network)
	state.console_history = state.console_history or {}
	state.console_grants = state.console_grants or load_grants()
	state.console_history_bytes = state.console_history_bytes or 0
	state.console_subscribers = state.console_subscribers or {}

	local output = drain_native()
	state.console_native = output ~= nil
	if output then
		capture(state, output.text)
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

	-- CONSOLE_SUBSCRIBE and CONSOLE_INPUT frames reach state.console_subscribe/console_input
	-- through network_handshake
	if not state.console_registered then
		state.console_registered = true
		hook.add("Logic", "main.src.console", function()
			state.console_tick()
		end)
	end
end

return server_console
