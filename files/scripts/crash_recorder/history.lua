-- Records calls before entering the engine, including calls whose effects are deferred. This sets up the hook's
-- block, its lookup tables and the dump stream; history_layout.lua generates the code.
local ffi = require("ffi")
local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module
local history_layout = dofile_once("mods/debug_helper/files/scripts/crash_recorder/history_layout.lua") ---@type crash_recorder_history_layout_module
local history_hook = dofile_once("mods/debug_helper/files/scripts/crash_recorder/history_hook.lua") ---@type crash_recorder_history_hook_module
local history_filter = dofile_once("mods/debug_helper/files/scripts/crash_recorder/history_filter.lua") ---@type table<string, boolean>
local history_key_calls = dofile_once("mods/debug_helper/files/scripts/crash_recorder/history_key_calls.lua") ---@type table<string, integer>

-- STREAM_TYPE is the dump's user stream ("AULN" in the file). VERSION is its format, for the offline decoder in the
-- decompile project's tests.
---@class crash_recorder_history_module
local history = { STREAM_TYPE = 0x4E4C5541, VERSION = 3 }

-- The block: one page of code, then the lock, lua_getinfo's mode, the state cache, the two filter tables and the
-- ring the hook writes
local CODE_BYTES = win32.PAGE_BYTES
local LOCK_OFFSET, MODE_OFFSET, STATES_OFFSET = 0x1000, 0x1004, 0x1100
local FILTER_OFFSET, KEYS_OFFSET, SNAPSHOT_OFFSET = 0x1500, 0x1900, 0x3000
local GETINFO_MODE = "Sl" -- the source and the current line
local MAX_API_NAME_CHARS = 128
local LUA_IMPORTS = {
	"lua_getstack",
	"lua_getinfo",
	"lua_type",
	"lua_tonumber",
	"lua_tolstring",
	"lua_gettop",
	"lua_settop",
	"lua_cpcall",
	"lua_pushlightuserdata",
	"luaJIT_setmode",
}

---@class crash_recorder_history_import_hook
---@field slot number
---@field original number
---@field entry number

---@class crash_recorder_history
---@field memory ffi.cdata*
---@field snapshot number the routine the handler calls to copy the ring into the dump
---@field names string the address-to-name dictionary saved after the snapshot in the dump stream
---@field name_map table<number, string>
---@field name_count integer
---@field size integer the dump stream's size
---@field status number address of the ring's status word
---@field hooks crash_recorder_history_import_hook[] lua_close first, so a failure leaves only the harmless one

---@class crash_recorder_history_names
---@field dictionary string
---@field count integer
---@field filtered table<number, boolean> bindings the wrapper forwards without recording
---@field keyed table<number, integer|false> key calls' tiers
---@field by_address table<number, string>

---Collects names from the actual registered C functions in this Lua VM
---@param image win32_loaded_image
---@return crash_recorder_history_names
local function collect_names(image)
	local funcinfo = require("jit.util").funcinfo
	local names, filtered, keyed = {}, {}, {}
	for name, value in pairs(_G) do
		if type(name) == "string" and name:match("^[%a_][%w_]*$") and #name <= MAX_API_NAME_CHARS and type(value) == "function" then
			local address = funcinfo(value).addr
			if address and win32.is_code(image, address) then
				if not names[address] or name < names[address] then names[address] = name end
				filtered[address] = filtered[address] ~= false and history_filter[name] == true
				keyed[address] = keyed[address] or history_key_calls[name]
			end
		end
	end
	local words = {}
	for address, name in pairs(names) do
		words[#words + 1] = win32.dword_string(address) .. name .. "\0"
	end
	return { dictionary = table.concat(words), count = #words, filtered = filtered, keyed = keyed, by_address = names }
end

---Copies a small, half-empty pointer table into the process-lifetime block. Numeric values go into a second table
---at the same index.
---@param address number
---@param entries table<number, boolean|integer>
local function prepare_filter(address, entries)
	local slots = history_layout.FILTER_SLOTS
	local keys = ffi.cast("uint32_t*", address)
	local count = 0
	for pointer, value in pairs(entries) do
		if value then
			count = count + 1
			assert(count < slots / 2, "Too many Lua history table entries")
			local index = history_layout.filter_slot(pointer)
			while keys[index] ~= 0 do
				index = (index + 1) % slots
			end
			keys[index] = pointer
			if type(value) == "number" then keys[index + slots] = value end
		end
	end
end

---Looks up the native imports by name. Missing imports leave the basic recorder usable.
---@return crash_recorder_history_imports
local function resolve_imports()
	assert(ffi.C.GetModuleHandleA("lua51.dll") ~= nil, "lua51.dll unavailable")
	local imports = {}
	for _, name in ipairs(LUA_IMPORTS) do
		imports[name] = assert(win32.procedure_address("lua51.dll", name), name .. " unavailable")
	end
	imports.GetTickCount = assert(win32.procedure_address("kernel32.dll", "GetTickCount"), "GetTickCount unavailable")
	return imports
end

---Fills the block and writes the hook's code into its first page, which then turns executable
---@param memory ffi.cdata*
---@param image win32_loaded_image
---@param imports crash_recorder_history_imports
---@param names crash_recorder_history_names
---@param pcall_slot number
---@param close_slot number
---@return crash_recorder_history
local function build(memory, image, imports, names, pcall_slot, close_slot)
	local base = win32.address_of(memory)
	local block = {
		lock = base + LOCK_OFFSET,
		states = base + STATES_OFFSET,
		snapshot = base + SNAPSHOT_OFFSET,
		mode = base + MODE_OFFSET,
		filter_entries = base + FILTER_OFFSET,
		key_entries = base + KEYS_OFFSET,
	}
	prepare_filter(block.filter_entries, names.filtered)
	prepare_filter(block.key_entries, names.keyed)
	ffi.copy(memory + MODE_OFFSET, GETINFO_MODE .. "\0", #GETINFO_MODE + 1)
	local pcall_original = ffi.cast("uint32_t*", pcall_slot)[0]
	local close_original = ffi.cast("uint32_t*", close_slot)[0]
	local generated = history_hook.generate(base, block, imports, image, pcall_original, close_original)
	assert(#generated.code <= CODE_BYTES, "Lua history code exceeds one page")
	ffi.copy(memory, generated.code, #generated.code)
	win32.struct_at("crash_history_snapshot", block.snapshot).version = history.VERSION
	assert(win32.make_executable(memory, CODE_BYTES), "Could not make Lua history code executable")
	return {
		memory = memory,
		snapshot = generated.snapshot,
		names = names.dictionary,
		name_map = names.by_address,
		name_count = names.count,
		size = history_layout.SNAPSHOT_BYTES + #names.dictionary,
		status = block.snapshot + history_layout.SNAPSHOT_STATUS,
		hooks = {
			{ slot = close_slot, original = close_original, entry = generated.close_entry },
			{ slot = pcall_slot, original = pcall_original, entry = generated.pcall_entry },
		},
	}
end

---Builds the process-lifetime block while all its code is still unreachable
---@param module ffi.cdata* the game executable
---@return crash_recorder_history
function history.prepare(module)
	local image_base = win32.address_of(module)
	local image = win32.open_image(module, image_base)
	local slots = win32.imports_of(module, image_base)
	local pcall_slot = assert(slots["lua51.dll!lua_pcall"], "lua_pcall import unavailable")
	local close_slot = assert(slots["lua51.dll!lua_close"], "lua_close import unavailable")
	local imports = resolve_imports()
	local names = collect_names(image)
	local memory = win32.allocate(SNAPSHOT_OFFSET + history_layout.SNAPSHOT_BYTES)
	assert(memory, "Could not allocate Lua crash history")
	local built, result = pcall(build, memory, image, imports, names, pcall_slot, close_slot)
	if not built then
		win32.free(memory)
		error(result, 0)
	end
	return result
end

---Initializes the immutable dictionary and format version in the dump stream
---@param buffer ffi.cdata*
---@param prepared crash_recorder_history
function history.prepare_stream(buffer, prepared)
	win32.struct_at("crash_history_snapshot", buffer).version = history.VERSION
	ffi.copy(buffer + history_layout.SNAPSHOT_BYTES, prepared.names, #prepared.names)
end

---Points both imports at the hook, or neither: a failed write puts back the ones already made
---@param prepared crash_recorder_history
function history.start(prepared)
	for _, hook in ipairs(prepared.hooks) do
		assert(ffi.cast("uint32_t*", hook.slot)[0] == hook.original, "Lua import changed during installation")
	end
	local status = ffi.cast("uint32_t*", prepared.status)
	status[0] = history_layout.STATUS_RECORDING
	for index, hook in ipairs(prepared.hooks) do
		if not win32.write_protected_dword(hook.slot, hook.entry) then
			for undone = index - 1, 1, -1 do
				win32.write_protected_dword(prepared.hooks[undone].slot, prepared.hooks[undone].original)
			end
			status[0] = 0
			error("Could not make Lua import page writable")
		end
	end
end

return history
