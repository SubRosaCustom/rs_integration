-- Remote server console for SRC clients: mirrors Lua print output to permitted
-- clients and runs their input through the ConsoleInput hook, like the real console.
-- Output, input and completion travel sealed (CONSOLE_SEALED) after a hybrid
-- X25519 + ML-KEM-768 handshake done natively by rs_utils; see README.md.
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
-- completion requests per connection: a burst for fast typing, then a steady rate
local COMPLETE_BURST = 5
local COMPLETE_PER_SECOND = 10

local function clock()
	local real_clock = os.realClock
	return real_clock and real_clock() or os.clock()
end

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
-- the server identity secret clients pin; created owner-only on first use
server_console.KEY_PATH = "remoteConsole.key"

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

local function enabled(state)
	-- off by default: a grant gives host-level access, so the operator must opt in
	return state.config.enableRemoteConsole == true
end

function server_console.access(state, player)
	local granted = enabled(state) and server_console.is_granted(state, player.phoneNumber)
	return granted, granted
end

---True while a remote console line runs, so terminal-only commands can refuse it.
function server_console.is_remote_input(state)
	return state.console_remote_input == true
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
	-- nothing written while disabled may reach a reader once it is enabled
	if text == "" or not enabled(state) then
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

local crypto_warnings = {}

local function native_library()
	return rawget(_G, "srcIntegrationNative")
end

-- loads or creates the identity once; nil while rs_utils lacks console crypto or the key fails
local function identity(state)
	if state.console_identity then
		return state.console_identity
	end
	local native = native_library()
	if not (native and native.consoleIdentity and native.newConsoleHandshake) then
		log.warn_limited(crypto_warnings, "native", "remote console needs an rs_utils build with console crypto")
		return nil
	end
	-- the key file is external state: report a bad one and keep the console closed
	local ok, public_key, fingerprint = pcall(native.consoleIdentity, server_console.KEY_PATH)
	if not ok then
		log.warn_limited(crypto_warnings, "key", "remote console key unavailable: %s", tostring(public_key))
		return nil
	end
	state.console_identity = public_key
	print(string.format("[SRC console] key fingerprint: %s", fingerprint))
	return public_key
end

local function send_access(state, connection, subscriber, error_text)
	local payload = {
		canRead = subscriber.can_read,
		canWrite = subscriber.can_write,
		error = error_text,
	}
	-- fresh session keys go with the access change that needs them
	local handshake = subscriber.handshake
	if handshake and not subscriber.offered then
		subscriber.offered = true
		payload.identity = state.console_identity
		payload.x25519 = handshake.x25519
		payload.mlkem = handshake.mlkem
	end
	network_session.enqueue_frame(state, connection, "CONSOLE_ACCESS", payload)
end

-- a reader needs a channel before anything is sent; without crypto it gets no access
local function start_session(state, subscriber)
	subscriber.channel = nil
	subscriber.handshake = nil
	subscriber.offered = false
	if not subscriber.can_read then
		return nil
	end
	if not identity(state) then
		-- stays closed until the client subscribes again, so ticks don't retry and resend
		subscriber.unavailable = true
		subscriber.can_read, subscriber.can_write = false, false
		return "server console encryption is unavailable"
	end
	subscriber.handshake = native_library().newConsoleHandshake()
	return nil
end

local function send_sealed(state, connection, subscriber, frame_type, payload)
	local inner = json.encode({ type = frame_type, payload = payload, })
	network_session.enqueue_frame(state, connection, "CONSOLE_SEALED", { box = subscriber.channel:seal(inner), })
end

-- a forged or broken frame ends the session; the client must subscribe again
local function fail_session(state, connection, reason)
	log.warn_limited(crypto_warnings, reason, "remote console session closed: %s", reason)
	state.console_subscribers[connection] = nil
	network_session.enqueue_frame(state, connection, "CONSOLE_ACCESS", {
		canRead = false,
		canWrite = false,
		error = reason,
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
		send_sealed(state, connection, subscriber, "CONSOLE_OUTPUT", { text = table.concat(parts), })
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
	if not enabled(state) and queue_count(state.console_history) > 0 then
		state.console_history = queue_new()
	end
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
			if subscriber.unavailable then
				can_read, can_write = false, false
			end
			if can_read ~= subscriber.can_read or can_write ~= subscriber.can_write then
				local error_text
				local was_reading = subscriber.can_read
				subscriber.can_read, subscriber.can_write = can_read, can_write
				if can_read ~= was_reading then
					subscriber.pending = queue_new()
					error_text = start_session(state, subscriber)
					if subscriber.can_read then
						append_history(state, subscriber)
					end
				end
				send_access(state, connection, subscriber, error_text)
			end
			if subscriber.channel then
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
		complete_tokens = COMPLETE_BURST,
		complete_refill = clock(),
		can_read = can_read,
		can_write = can_write,
	}
	state.console_subscribers[connection] = subscriber
	local error_text = start_session(state, subscriber)
	if subscriber.can_read then
		append_history(state, subscriber)
	end
	send_access(state, connection, subscriber, error_text)
end

local function on_key(state, network, connection, client_public, ciphertext)
	local player = network.get_connection_player(state, connection)
	local subscriber = state.console_subscribers[connection]
	if not player or not player.isActive or not subscriber or not subscriber.offered then
		return
	end
	local handshake = subscriber.handshake
	if not handshake or type(client_public) ~= "string" or type(ciphertext) ~= "string" then
		fail_session(state, connection, "unexpected console key")
		return
	end
	subscriber.handshake = nil
	local channel = handshake:accept(client_public, ciphertext)
	if not channel then
		fail_session(state, connection, "console key exchange failed")
		return
	end
	subscriber.channel = channel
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
	state.console_remote_input = true
	-- the flag must not outlive the line, even when a command raises
	local ok, err = pcall(hook.run, "ConsoleInput", line)
	state.console_remote_input = false
	if not ok then
		error(err, 0)
	end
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

-- always replies, so the client never waits on a request; line is set only for a Tab
local function on_complete(state, network, connection, id, line, tab)
	local player = network.get_connection_player(state, connection)
	local subscriber = state.console_subscribers[connection]
	if not player or not player.isActive or not subscriber or type(line) ~= "string" then
		return
	end
	-- the client debounces; this only bounds a misbehaving one, so excess is dropped
	local now = clock()
	subscriber.complete_tokens = math.min(COMPLETE_BURST,
		subscriber.complete_tokens + (now - subscriber.complete_refill) * COMPLETE_PER_SECOND)
	subscriber.complete_refill = now
	if subscriber.complete_tokens < 1 then
		return
	end
	subscriber.complete_tokens = subscriber.complete_tokens - 1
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
	send_sealed(state, connection, subscriber, "CONSOLE_COMPLETION", reply)
end

-- only input and completion travel inside the sealed channel from the client
local function on_sealed(state, network, connection, box)
	local subscriber = state.console_subscribers[connection]
	if not subscriber or not subscriber.channel then
		return
	end
	local text = type(box) == "string" and subscriber.channel:open(box)
	if not text then
		fail_session(state, connection, "console frame failed authentication")
		return
	end
	local ok, frame = pcall(json.decode, text)
	if not ok or type(frame) ~= "table" or type(frame.payload) ~= "table" then
		fail_session(state, connection, "malformed sealed console frame")
		return
	end
	local payload = frame.payload
	if frame.type == "CONSOLE_INPUT" then
		on_input(state, network, connection, payload.line)
	elseif frame.type == "CONSOLE_COMPLETE" then
		on_complete(state, network, connection, payload.id, payload.line, payload.tab)
	end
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
	state.console_key = function(connection, client_public, ciphertext)
		on_key(state, network, connection, client_public, ciphertext)
	end
	state.console_sealed = function(connection, box)
		on_sealed(state, network, connection, box)
	end

	-- CONSOLE_SUBSCRIBE, CONSOLE_KEY and CONSOLE_SEALED frames reach the
	-- state.console_* callbacks through network_handshake
	if not state.console_registered then
		state.console_registered = true
		hook.add("Logic", "main.src.console", function()
			state.console_tick()
		end)
	end
end

return server_console
