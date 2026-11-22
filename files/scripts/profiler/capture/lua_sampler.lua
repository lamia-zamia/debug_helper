-- What the sampler thread saw running in Lua, with the JIT left on: turns LuaJIT's own pointers into names.
-- How and why, and the offsets: docs/profiler.md in this mod and docs/luajit.md in the repo root.

local ffi = require("ffi")
local hook_block = dofile_once("mods/debug_helper/files/scripts/profiler/native/hook_block.lua") ---@type profiler_hook_block_module
local luajit_abi = dofile_once("mods/debug_helper/files/scripts/shared/luajit_abi.lua") ---@type luajit_abi_module
local LUA_SAMPLE_COUNT = hook_block.LUA_SAMPLE_COUNT
local TWO_TO_32 = 4294967296
local TYPE_FUNCTION, TYPE_PROTO, TYPE_STRING = 8, 7, 4
local FFID_LUA, FFID_C = 0, 1
local MAX_CHUNK_NAME_LENGTH = 260
local LUA_MASKCOUNT = 8
local NEVER_FIRING_COUNT = 0x7FFFFFFF

---@class profiler_lua_sample_entry
---@field kind profiler_lua_sample_kind
---@field name string file, API or builtin name
---@field line integer where a Lua function starts, 0 otherwise
---@field samples integer
---@field callers table<string, integer> "path:line" of the Lua function that called it, or the callback it ran in

---@alias profiler_lua_sample_kind "compiled"|"api"|"builtin"|"interpreted"|"gc"|"jit"|"unknown"

---@class profiler_lua_sampler_module
local lua_sampler = {}

---Whether a foreign address can be read now
---@param address number
---@param size integer
---@return boolean
local function readable(address, size)
	return address ~= 0 and ffi.C.IsBadReadPtr(ffi.cast("void*", address), size) == 0
end

---@param address number
---@return integer
local function dword_at(address)
	return ffi.cast("uint32_t*", address)[0]
end

---@param address number
---@return integer
local function byte_at(address)
	return ffi.cast("uint8_t*", address)[0]
end

local names = nil ---@type {api:table<integer, string>, builtin:table<integer, string>}?

---Names this state's C functions by their address and its builtins by id. Other states register the same game API
---addresses, and builtin ids are fixed by the DLL
---@return {api:table<integer, string>, builtin:table<integer, string>}
local function function_names()
	if names then return names end
	names = { api = {}, builtin = {} }
	---@param prefix string
	---@param library table
	local function add_library(prefix, library)
		for key, value in pairs(library) do
			if type(key) == "string" and type(value) == "function" then
				local text = tostring(value)
				local ffid = tonumber(text:match("builtin#(%d+)"))
				local address = tonumber(text:match("0x(%x+)") or "", 16)
				if ffid then
					names.builtin[ffid] = names.builtin[ffid] or prefix .. key
				elseif address and readable(address, 24) and byte_at(address + luajit_abi.FUNCTION_FFID) == FFID_C then
					names.api[dword_at(address + luajit_abi.FUNCTION_C_ADDRESS)] = prefix .. key
				end
			end
		end
	end
	for library_name, library in pairs(package and package.loaded or {}) do
		if type(library) == "table" and library_name ~= "_G" then add_library(library_name .. ".", library) end
	end
	add_library("", _G)
	return names
end

---Chunk name and first line of a prototype, or nil when it does not look like one
---@param proto number
---@return string? path
---@return integer line
local function proto_location(proto)
	if not readable(proto, luajit_abi.PROTO_SIZE) or byte_at(proto + luajit_abi.FUNCTION_TYPE) ~= TYPE_PROTO then return nil, 0 end
	local chunk_name = dword_at(proto + luajit_abi.PROTO_CHUNK_NAME)
	if not readable(chunk_name, luajit_abi.STRING_TEXT) or byte_at(chunk_name + luajit_abi.FUNCTION_TYPE) ~= TYPE_STRING then return nil, 0 end
	local length = dword_at(chunk_name + luajit_abi.STRING_LENGTH)
	if length > MAX_CHUNK_NAME_LENGTH or not readable(chunk_name + luajit_abi.STRING_TEXT, length) then return nil, 0 end
	local path = ffi.string(ffi.cast("const char*", chunk_name + luajit_abi.STRING_TEXT), length)
	return path, ffi.cast("int32_t*", proto + luajit_abi.PROTO_FIRST_LINE)[0]
end

---What a GCfunc pointer from another state is. Freed or reused memory fails the type checks
---@param address number
---@return profiler_lua_sample_kind? kind "compiled" stands for any Lua function here
---@return string name
---@return integer line
local function describe(address)
	if not readable(address, luajit_abi.FUNCTION_C_ADDRESS + 4) or byte_at(address + luajit_abi.FUNCTION_TYPE) ~= TYPE_FUNCTION then
		return nil, "", 0
	end
	local ffid = byte_at(address + luajit_abi.FUNCTION_FFID)
	if ffid == FFID_LUA then
		local path, line = proto_location(dword_at(address + luajit_abi.FUNCTION_PC) - luajit_abi.PROTO_SIZE)
		if path then return "compiled", path, line end
		return nil, "", 0
	end
	if ffid == FFID_C then
		local c_address = dword_at(address + luajit_abi.FUNCTION_C_ADDRESS)
		return "api", function_names().api[c_address] or ("C function 0x%08x"):format(c_address), 0
	end
	return "builtin", function_names().builtin[ffid] or ("builtin #%d"):format(ffid), 0
end

---@class profiler_lua_location
---@field path string
---@field line integer
---@field key string "path:line"

---Where a Lua function is, or nil for anything else
---@param cache table<number, profiler_lua_location|false>
---@param address number
---@return profiler_lua_location?
local function lua_location(cache, address)
	local cached = cache[address]
	if cached ~= nil then return cached or nil end
	local kind, path, line = describe(address)
	local location = kind == "compiled" and { path = path, line = line, key = path .. ":" .. line } or false
	cache[address] = location
	return location or nil
end

---Counts one sample in a bucket
---@param bucket profiler_bucket
---@param kind profiler_lua_sample_kind
---@param name string
---@param line integer
---@param caller string?
local function add_sample(bucket, kind, name, line, caller)
	local key = kind .. "|" .. name .. ":" .. line
	local entry = bucket.lua_samples[key]
	if not entry then
		entry = { kind = kind, name = name, line = line, samples = 0, callers = {} }
		bucket.lua_samples[key] = entry
	end
	entry.samples = entry.samples + 1
	if caller then entry.callers[caller] = (entry.callers[caller] or 0) + 1 end
	bucket.lua_sample_count = bucket.lua_sample_count + 1
end

---Merges a bucket's samples into another
---@param into profiler_bucket
---@param bucket profiler_bucket
function lua_sampler.merge(into, bucket)
	for key, entry in pairs(bucket.lua_samples) do
		local merged = into.lua_samples[key]
		if not merged then
			merged = { kind = entry.kind, name = entry.name, line = entry.line, samples = 0, callers = {} }
			into.lua_samples[key] = merged
		end
		merged.samples = merged.samples + entry.samples
		for caller, count in pairs(entry.callers) do
			merged.callers[caller] = (merged.callers[caller] or 0) + count
		end
	end
	into.lua_sample_count = into.lua_sample_count + bucket.lua_sample_count
end

---Kind, name and line of one sample, plus its caller or the callback it ran in
---@param sample profiler_lua_sample
---@param cache table<number, profiler_lua_location|false>
---@return profiler_lua_sample_kind kind
---@return string name
---@return integer line
---@return string? caller
local function classify(sample, cache)
	local vmstate, running = sample.vmstate, sample.running
	if vmstate > 0 or vmstate == luajit_abi.VMSTATE_C then
		local kind, name, line = describe(running)
		if not kind or (kind == "compiled" and vmstate == luajit_abi.VMSTATE_C) then return "unknown", "(frame not readable)", 0, nil end
		local caller = kind ~= "compiled" and sample.caller ~= 0 and lua_location(cache, sample.caller)
		return kind, name, line, caller and caller.key or nil
	end
	local callback = lua_location(cache, running)
	if vmstate == luajit_abi.VMSTATE_INTERPRETER then
		if not callback then return "unknown", "(interpreted, callback not readable)", 0, nil end
		return "interpreted", callback.path, callback.line, nil
	end
	return vmstate == luajit_abi.VMSTATE_GC and "gc" or "jit", "", 0, callback and callback.key or nil
end

---Reads what the sampler thread wrote since the last read
---@param session profiler_session
function lua_sampler.read(session)
	local control = session.block.control
	local write_position = control.lua_sample_write
	local unread = (write_position - session.lua_sample_cursor) % TWO_TO_32
	if unread > LUA_SAMPLE_COUNT then
		session.lua_samples_lost = session.lua_samples_lost + (unread - LUA_SAMPLE_COUNT)
		session.lua_sample_cursor = (write_position - LUA_SAMPLE_COUNT) % TWO_TO_32
	end
	-- Pointers are only trusted for this read: a freed function's address can be reused by the next frame.
	local cache = {} ---@type table<number, profiler_lua_location|false>
	local samples = session.block.lua_samples
	local sample_index = session.lua_sample_cursor
	while sample_index ~= write_position do
		local kind, name, line, caller = classify(samples[sample_index % LUA_SAMPLE_COUNT], cache)
		add_sample(session.open_bucket, kind, name, line, caller)
		add_sample(session.lifetime_bucket, kind, name, line, caller)
		session.lua_samples_read = session.lua_samples_read + 1
		sample_index = (sample_index + 1) % TWO_TO_32
	end
	session.lua_sample_cursor = sample_index
end

---Turns the Lua half of the sampler on if this lua51.dll has the expected layout: a marker hook set on the reader's
---own state has to show up at the measured offset. Call from inside the profiler's tick
---@param session profiler_session
---@return string status shown in the report
function lua_sampler.enable(session)
	local control = session.block.control
	if control.sleep_function == 0 then return "off, no sampler thread" end
	if control.lua_sethook == 0 or control.lua_gethook == 0 then return "off, lua_sethook not found" end
	local state = control.last_lua_state
	if not readable(state, luajit_abi.LUA_STATE_SIZE) then return "off, own Lua state not readable" end
	local get_hook = ffi.cast("void*(*)(uint32_t)", control.lua_gethook)
	if get_hook(state) ~= nil then return "off, own Lua state already has a hook" end
	local global = dword_at(state + luajit_abi.LUA_STATE_GLOBAL)
	if not readable(global, luajit_abi.GLOBAL_JIT_BASE + 4) then return "off, global state not readable" end
	local set_hook = ffi.cast("int(*)(uint32_t, uint32_t, int, int)", control.lua_sethook)
	local marker = control.read_timestamp_stub -- a real function, in case the hook ever fires
	set_hook(state, marker, LUA_MASKCOUNT, NEVER_FIRING_COUNT)
	local seen = dword_at(global + luajit_abi.GLOBAL_HOOK_FUNCTION)
	set_hook(state, 0, 0, 0)
	if seen ~= marker then return ("off, unexpected lua51.dll layout (hook at +0x%x read 0x%x)"):format(luajit_abi.GLOBAL_HOOK_FUNCTION, seen) end
	control.lua_sampler_enabled = 1
	return "on"
end

return lua_sampler
