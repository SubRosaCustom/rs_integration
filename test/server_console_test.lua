-- Run from rs_integration/: lua test/server_console_test.lua
package.path = "./?.lua;" .. package.path
package.preload["main.json"] = function() return dofile("test/main/json.lua") end
local warnings = {}
package.loaded["main.src.log"] = {
	info = function() end,
	warn = function(format, ...)
		warnings[#warnings + 1] = string.format(format, ...)
	end,
	warn_limited = function(_, _, format, ...)
		warnings[#warnings + 1] = string.format(format, ...)
	end,
}

local printed = {}
_G.print = function(...)
	printed[#printed + 1] = table.concat({ ... }, "\t")
end

local hooks, sent, console_inputs = {}, {}, {}
_G.hook = {
	add = function(name, _, fn)
		hooks[name] = fn
	end,
	run = function(name, data)
		if name == "ConsoleAutoComplete" then
			assert(not data.response:find("%[", 1), "autocomplete errors are caught")
			data.response = "/kick " .. data.response:match("%S+$")
			return
		end
		assert(name == "ConsoleInput")
		console_inputs[#console_inputs + 1] = data
	end,
	plugins = {
		admin = {
			isEnabled = true,
			commands = {
				["/kick"] = { info = "Kick a player.", usage = "<player>", },
				["/kill"] = { info = "Kill a player.", alias = { "slay", }, },
			},
		},
		off = { isEnabled = false, commands = { ["/kickall"] = {}, }, },
	},
	autoCompleteCommand = function(word)
		if ("/kick"):find(word, 1, true) or ("kick"):find(word, 1, true) then
			return "/kick", { info = "Kick a player.", usage = "<player>", }
		end
	end,
}

-- console traffic is CONSOLE_* sync frames, not Lua events
package.loaded["main.src.network_session"] = {
	enqueue_frame = function(_, connection, frame_type, payload)
		sent[#sent + 1] = { player = connection.player, name = frame_type, payload = payload, }
		return true
	end,
}

local admin = { name = "admin", phoneNumber = 1, isAdmin = false, isActive = true, }
local moderator = { name = "mod", phoneNumber = 2, isAdmin = false, isActive = true, }
local guest = { name = "gu\27[2Kest", phoneNumber = 3, isAdmin = true, isActive = true, }
local connections = {}
for _, player in ipairs({ admin, moderator, guest, }) do
	connections[player] = { is_open = true, player = player, }
end

local network = {
	get_connection_player = function(_, connection)
		return connection.player
	end,
}
local state = { config = { enableRemoteConsole = true, }, }

local server_console = require("main.src.server_console")
server_console.GRANTS_PATH = os.tmpname()
local grants_file = assert(io.open(server_console.GRANTS_PATH, "wb"))
grants_file:write('{"phoneNumbers":[1,2]}')
grants_file:close()
server_console.install(state, network)
server_console.install(state, network)

local function take(name)
	local found = {}
	for _, event in ipairs(sent) do
		if event.name == name then
			found[#found + 1] = event
		end
	end
	sent = {}
	return found
end

print("before", 1)
assert(printed[1] == "before\t1", "original print still runs")

state.console_subscribe(connections[admin], true)
state.console_subscribe(connections[moderator], true)
state.console_subscribe(connections[guest], true)
local access = take("CONSOLE_ACCESS")
assert(#access == 3)
assert(access[1].payload.canRead == true and access[1].payload.canWrite == true, "admin reads and writes")
assert(access[2].payload.canRead == true and access[2].payload.canWrite == true, "granted player reads and writes")
assert(access[3].payload.canRead == false and access[3].payload.canWrite == false, "admin status alone grants nothing")

hooks.Logic()
local output = take("CONSOLE_OUTPUT")
assert(#output == 2, "history goes to readers only")
assert(output[1].payload.text == "before\t1\n")

assert(warnings[1]:find("mirroring Lua print only", 1, true), "missing native capture is reported")
state.console_input(connections[guest], "ban someone")
assert(#warnings == 2, "refused input is logged")
assert(#console_inputs == 0, "guest input refused")
state.console_input(connections[admin], "/mode\r\nround")
assert(console_inputs[1] == "/moderound", "control characters stripped")

hooks.Logic()
output = take("CONSOLE_OUTPUT")
assert(#output == 2 and output[1].payload.text:find("admin %(1%):"), "input echoed to readers")
assert(warnings[2]:find("gu[2Kest", 1, true) and not warnings[2]:find("\27", 1, true), "names lose escape characters")
for _, event in ipairs(output) do
	assert(event.player ~= guest, "guest never receives output")
end

-- losing permission is noticed on the next tick and stops output
server_console.set_granted(state, 2, false)
local saved = assert(io.open(server_console.GRANTS_PATH, "rb")):read("*a")
assert(saved:find("%[1%]"), "revocation persisted: " .. saved)
print("secret")
hooks.Logic()
access = take("CONSOLE_ACCESS")
assert(#access == 1 and access[1].player == moderator and access[1].payload.canRead == false, "revoked player loses access")
state.console_subscribe(connections[admin], false)
print("after")
hooks.Logic()
assert(#take("CONSOLE_OUTPUT") == 0, "unsubscribed and unpermitted players get nothing")

connections[moderator].is_open = false
hooks.Logic()
assert(state.console_subscribers[connections[moderator]] == nil, "closed connections are dropped")
-- completion: suggestions for every writer request, the hook only on a rate-limited Tab
local clock_now = 10
os.realClock = function() return clock_now end
connections[admin].is_open = true
server_console.set_granted(state, 1, true)
state.console_subscribe(connections[admin], true)
sent = {}
state.console_complete(connections[admin], 4, "ki", false)
local completion = take("CONSOLE_COMPLETION")
assert(#completion == 1 and completion[1].payload.id == 4 and completion[1].payload.line == nil, "suggest-only reply")
local names = completion[1].payload.suggestions
assert(#names == 2 and names[1].name == "/kick" and names[2].name == "/kill", "enabled commands sorted")
assert(names[1].usage == "<player>", "usage included")
state.console_complete(connections[admin], 5, "sl", false)
assert(take("CONSOLE_COMPLETION")[1].payload.suggestions[1].name == "/kill", "aliases match")
state.console_complete(connections[admin], 6, "kick bo", true)
completion = take("CONSOLE_COMPLETION")[1].payload
assert(completion.line == "/kick bo" and #completion.suggestions == 1, "tab runs ConsoleAutoComplete")
state.console_complete(connections[admin], 7, "kick bo", true)
assert(take("CONSOLE_COMPLETION")[1].payload.line == nil, "tab rate limited")
clock_now = clock_now + 1
state.console_complete(connections[admin], 8, "kick [", true)
assert(take("CONSOLE_COMPLETION")[1].payload.line == nil, "hook error still replies")
state.console_subscribe(connections[guest], false)
state.console_complete(connections[guest], 9, "ki", true)
assert(#take("CONSOLE_COMPLETION") == 0, "non-subscribers get no reply")
state.console_subscribe(connections[guest], true)
sent = {}
state.console_complete(connections[guest], 9, "ki", true)
completion = take("CONSOLE_COMPLETION")[1].payload
assert(#completion.suggestions == 0 and completion.line == nil, "no completion without write access")
state.console_subscribe(connections[admin], false)
state.console_subscribe(connections[guest], false)
server_console.set_granted(state, 1, false)
os.realClock = nil

-- disabled by config: granted players are refused everything
state.config.enableRemoteConsole = false
connections[admin].is_open = true
server_console.set_granted(state, 1, true)
sent = {}
state.console_subscribe(connections[admin], true)
access = take("CONSOLE_ACCESS")
assert(#access == 1 and access[1].payload.canRead == false and access[1].payload.canWrite == false, "disabled console refuses grants")
state.console_complete(connections[admin], 10, "ki", true)
completion = take("CONSOLE_COMPLETION")[1].payload
assert(#completion.suggestions == 0 and completion.line == nil, "disabled console gives no completion")
local inputs_before = #console_inputs
state.console_input(connections[admin], "status")
assert(#console_inputs == inputs_before, "disabled console runs nothing")
state.console_subscribe(connections[admin], false)
state.config.enableRemoteConsole = true

os.remove(server_console.GRANTS_PATH)
io.stdout:write("server_console_test: ok\n")

-- with rs_utils capture, stdout is drained natively and print is left alone
package.loaded["main.src.server_console"] = nil
local native_output = { text = "boot\n", dropped = 0, }
_G.srcIntegrationNative = {
	drainConsoleOutput = function()
		local output = native_output
		native_output = { text = "", dropped = 0, }
		return output.text, output.dropped
	end,
}
local plain_print = function() end
_G.print = plain_print
hooks = {}
local native_state = { config = { enableRemoteConsole = true, }, }
local native_console = require("main.src.server_console")
native_console.GRANTS_PATH = os.tmpname()
local native_grants = assert(io.open(native_console.GRANTS_PATH, "wb"))
native_grants:write('{"phoneNumbers":[1]}')
native_grants:close()
native_console.install(native_state, network)
assert(_G.print == plain_print, "print is not wrapped when native capture works")
connections[admin].is_open = true
native_state.console_subscribe(connections[admin], true)
sent = {}
native_output = { text = "\27[31mLua error\n", dropped = 12, }
hooks.Logic()
output = take("CONSOLE_OUTPUT")
assert(#output == 1, "one chunk per tick")
assert(output[1].payload.text:find("boot\n", 1, true), "startup output is kept as history")
assert(output[1].payload.text:find("12 bytes of console output dropped", 1, true), "drops are reported")
assert(output[1].payload.text:find("Lua error", 1, true), "native output reaches readers")
os.remove(native_console.GRANTS_PATH)
_G.srcIntegrationNative = nil
io.stdout:write("server_console_test native: ok\n")
