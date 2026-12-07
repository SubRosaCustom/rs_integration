-- Run from rs_integration/: lua test/server_console_test.lua
package.path = "./?.lua;" .. package.path
package.preload["main.json"] = function() return dofile("test/main/json.lua") end
local warnings = {}
package.loaded["main.src.log"] = {
	info = function() end,
	warn = function(format, ...)
		warnings[#warnings + 1] = string.format(format, ...)
	end,
}

local printed = {}
_G.print = function(...)
	printed[#printed + 1] = table.concat({ ... }, "\t")
end

local hooks, handlers, sent, console_inputs = {}, {}, {}, {}
_G.hook = {
	add = function(name, _, fn)
		hooks[name] = fn
	end,
	run = function(name, line)
		assert(name == "ConsoleInput")
		console_inputs[#console_inputs + 1] = line
	end,
}

local src = {
	onClientEvent = function(name, fn)
		handlers[name] = fn
	end,
	emitClientEvent = function(player, name, ...)
		sent[#sent + 1] = { player = player, name = name, args = { ... }, }
	end,
}

local admin = { name = "admin", phoneNumber = 1, isAdmin = false, isActive = true, }
local moderator = { name = "mod", phoneNumber = 2, isAdmin = false, isActive = true, }
local guest = { name = "guest", phoneNumber = 3, isAdmin = true, isActive = true, }
local connections = {}
for _, player in ipairs({ admin, moderator, guest, }) do
	connections[player] = { is_open = true, player = player, }
end

local network = {
	get_connection_player = function(_, connection)
		return connection.player
	end,
}
local state = { config = {}, }

local server_console = require("main.src.server_console")
server_console.GRANTS_PATH = os.tmpname()
local grants_file = assert(io.open(server_console.GRANTS_PATH, "wb"))
grants_file:write('{"phoneNumbers":[1,2]}')
grants_file:close()
server_console.install(state, src, network)
server_console.install(state, src, network)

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

handlers["src.console.subscribe"](connections[admin], true)
handlers["src.console.subscribe"](connections[moderator], true)
handlers["src.console.subscribe"](connections[guest], true)
local access = take("src.console.access")
assert(#access == 3)
assert(access[1].args[1] == true and access[1].args[2] == true, "admin reads and writes")
assert(access[2].args[1] == true and access[2].args[2] == true, "granted player reads and writes")
assert(access[3].args[1] == false and access[3].args[2] == false, "admin status alone grants nothing")

hooks.Logic()
local output = take("src.console.output")
assert(#output == 2, "history goes to readers only")
assert(output[1].args[1] == "before\t1\n")

handlers["src.console.input"](connections[guest], "ban someone")
assert(#warnings == 1)
assert(#console_inputs == 0, "guest input refused")
handlers["src.console.input"](connections[admin], "/mode\r\nround")
assert(console_inputs[1] == "/moderound", "control characters stripped")

hooks.Logic()
output = take("src.console.output")
assert(#output == 2 and output[1].args[1]:find("admin %(1%):"), "input echoed to readers")
for _, event in ipairs(output) do
	assert(event.player ~= guest, "guest never receives output")
end

-- losing permission is noticed on the next tick and stops output
server_console.set_granted(state, 2, false)
local saved = assert(io.open(server_console.GRANTS_PATH, "rb")):read("*a")
assert(saved:find("%[1%]"), "revocation persisted: " .. saved)
print("secret")
hooks.Logic()
access = take("src.console.access")
assert(#access == 1 and access[1].player == moderator and access[1].args[1] == false, "revoked player loses access")
handlers["src.console.subscribe"](connections[admin], false)
print("after")
hooks.Logic()
assert(#take("src.console.output") == 0, "unsubscribed and unpermitted players get nothing")

connections[moderator].is_open = false
hooks.Logic()
assert(state.console_subscribers[connections[moderator]] == nil, "closed connections are dropped")
os.remove(server_console.GRANTS_PATH)
io.stdout:write("server_console_test: ok\n")
