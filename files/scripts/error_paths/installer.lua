-- Full chunk paths in the engine's Lua error log. The logger builds its traceback with a copy of Lua 5.2's
-- luaL_traceback, which prints LuaJIT's short_src. Noita loads chunks under their bare path, so short_src cuts
-- every name past 45 characters to [string "mods/.../capt..."], in the message and in every frame. The one call
-- to that builder is pointed at a stub that runs formatter.lua in the erroring state instead, and falls back to
-- the builder if that fails for any reason.
local ffi = require("ffi")
local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module
local luajit_abi = dofile_once("mods/debug_helper/files/scripts/shared/luajit_abi.lua") ---@type luajit_abi_module

---@class error_paths_module
local error_paths = {}

local LUA_LIBRARY = "lua51.dll"
local FORMATTER_PATH = "mods/debug_helper/files/scripts/error_paths/formatter.lua"
local FORMATTER_CHUNK_NAME = "=debug_helper error formatter\0"
local MARKER = "NOITA_DEBUG_HELPER_ERROR_PATHS"
local LUA_GLOBALSINDEX = -10002
-- Where the builder is: the function that pushes this header, entered through the frame prologue
local TRACEBACK_HEADER = "  Stack traceback:\0"
local PUSH_IMMEDIATE, CALL_RELATIVE, PADDING = "\x68", 0xE8, 0xCC
local FRAME_PROLOGUE = "\x55\x8B\xEC" -- push ebp; mov ebp, esp
local READ_MESSAGE = "\x8B\x45\x08" -- mov eax, [ebp + 8]: the message, the builder's one stack argument
local PROLOGUE_BYTES = 32 -- how far into the builder the message is read
local MAX_ENTRY_DISTANCE = 0x400 -- how far before the header's push the builder's entry may lie
local CALL_BYTES = 5
local CODE_BYTES = 0x100 -- the stub; the chunk name and the formatter's source follow
local STUB_FUNCTIONS = {
	"lua_gettop",
	"lua_settop",
	"lua_type",
	"lua_pushstring",
	"lua_pushcclosure",
	"lua_pushvalue",
	"lua_pcall",
	"luaL_loadbuffer",
}

---@class error_paths_formatter
---@field chunk_name number address of the NUL-terminated chunk name
---@field source number address of the source
---@field size integer source bytes

---Addresses of a pattern's occurrences in the given sections
---@param image win32_loaded_image
---@param sections win32_image_section[]
---@param pattern string
---@return number[]
local function find_in_sections(image, sections, pattern)
	local found = {}
	for _, section in ipairs(sections) do
		local text = ffi.string(image.bytes + section.relative_address, section.size)
		local position = text:find(pattern, 1, true)
		while position do
			found[#found + 1] = image.image_base + section.relative_address + position - 1
			position = text:find(pattern, position + 1, true)
		end
	end
	return found
end

---Bytes of the loaded image at an address
---@param image win32_loaded_image
---@param address number
---@param count integer
---@return string
local function bytes_at(image, address, count)
	return ffi.string(image.bytes + (address - image.image_base), count)
end

---Entry of the function holding an instruction: the first byte after the padding before it
---@param image win32_loaded_image
---@param address number
---@return number
local function function_entry(image, address)
	local padding = string.char(PADDING, PADDING)
	for entry = address, address - MAX_ENTRY_DISTANCE, -1 do
		if bytes_at(image, entry - 2, 2) == padding then return entry end
	end
	error(("no function entry within 0x%x bytes before 0x%x"):format(MAX_ENTRY_DISTANCE, address))
end

---Entry of the engine's traceback builder, checked against the convention the stub copies
---@param image win32_loaded_image
---@return number
local function find_builder(image)
	local pushes = {}
	for _, header in ipairs(find_in_sections(image, image.data_sections, TRACEBACK_HEADER)) do
		for _, push in ipairs(find_in_sections(image, image.code_sections, PUSH_IMMEDIATE .. win32.dword_string(header))) do
			pushes[#pushes + 1] = push
		end
	end
	assert(#pushes == 1, ("expected one push of the traceback header, found %d"):format(#pushes))
	local entry = function_entry(image, pushes[1])
	local prologue = bytes_at(image, entry, PROLOGUE_BYTES)
	assert(prologue:sub(1, #FRAME_PROLOGUE) == FRAME_PROLOGUE, ("builder at 0x%x has no frame prologue"):format(entry))
	assert(prologue:find(READ_MESSAGE, 1, true), ("builder at 0x%x does not read its message at [ebp + 8]"):format(entry))
	return entry
end

---Addresses of the call instructions (E8 rel32) that target an address
---@param image win32_loaded_image
---@param target number
---@return number[]
local function calls_to(image, target)
	local found = {}
	for _, section in ipairs(image.code_sections) do
		local bytes = image.bytes + section.relative_address
		local section_address = image.image_base + section.relative_address
		for offset = 0, section.size - CALL_BYTES do
			if bytes[offset] == CALL_RELATIVE and ffi.cast("int32_t*", bytes + offset + 1)[0] == target - (section_address + offset + CALL_BYTES) then
				found[#found + 1] = section_address + offset
			end
		end
	end
	return found
end

---The engine's traceback builder and the one call to it, the logger's
---@param image win32_loaded_image
---@return number builder
---@return number call
function error_paths.locate(image)
	local builder = find_builder(image)
	local calls = calls_to(image, builder)
	assert(#calls == 1, ("expected one call to the traceback builder at 0x%x, found %d"):format(builder, #calls))
	return builder, calls[1]
end

---The lua51.dll exports the stub calls
---@return table<string, number>
function error_paths.stub_functions()
	local functions = {}
	for _, name in ipairs(STUB_FUNCTIONS) do
		functions[name] = assert(win32.procedure_address(LUA_LIBRARY, name), name .. " unavailable")
	end
	return functions
end

---debug.getinfo's C function, read from a throwaway state. It works pushed into any state, including the ones
---the game opens without a debug library.
---@return number
function error_paths.getinfo_function()
	---A lua51.dll export as a callable function pointer
	---@param name string
	---@param signature string
	---@return any
	local function export(name, signature)
		return ffi.cast(signature, assert(win32.procedure_address(LUA_LIBRARY, name), name .. " unavailable"))
	end
	local new_state = export("luaL_newstate", "void*(*)(void)")
	local open_libraries = export("luaL_openlibs", "void(*)(void*)")
	local get_field = export("lua_getfield", "void(*)(void*, int, const char*)")
	local to_c_function = export("lua_tocfunction", "void*(*)(void*, int)")
	local close = export("lua_close", "void(*)(void*)")
	local state = new_state()
	assert(state ~= nil, "luaL_newstate failed")
	open_libraries(state)
	get_field(state, LUA_GLOBALSINDEX, "debug")
	get_field(state, -1, "getinfo")
	local address = win32.address_of(to_c_function(state, -1))
	close(state)
	assert(address ~= 0, "debug.getinfo is not a C function")
	return address
end

---The stub the logger calls in the builder's place. Same convention as the builder: the state in ecx and edx, the
---message at [esp + 4], the caller pops. Leaves one string on the state's stack, as the builder does.
---@param assembler x86_assembler
---@param functions table<string, number>
---@param getinfo number
---@param formatter error_paths_formatter
---@param builder number
local function emit_stub(assembler, functions, getinfo, formatter, builder)
	local eax, ebx, ecx, edx, esi, edi, ebp, esp = x86.eax, x86.ebx, x86.ecx, x86.edx, x86.esi, x86.edi, x86.ebp, x86.esp
	local message = x86.at(ebp, 8)
	local saved_registers = x86.at(ebp, -12) -- esp with ebx, esi and edi pushed
	assembler:begin_routine()
	assembler:push(ebp)
	assembler:mov(ebp, esp)
	assembler:push(ebx)
	assembler:push(esi)
	assembler:push(edi)
	assembler:mov(esi, ecx)
	assembler:mov(edi, edx)
	-- The formatter reads the stack it runs on, so it only stands in when that is the stack the builder reads
	assembler:cmp(esi, edi)
	assembler:jne("builder")
	assembler:mov(eax, message)
	assembler:test(eax, eax)
	assembler:je("builder")
	-- Arguments of these cdecl calls stay pushed: esp comes back from ebp on the way out, which keeps every jump short
	assembler:call_stdcall(functions.lua_gettop, esi)
	assembler:mov(ebx, eax)
	assembler:call_stdcall(functions.luaL_loadbuffer, esi, formatter.source, formatter.size, formatter.chunk_name)
	assembler:test(eax, eax)
	assembler:jne("restore")
	assembler:call_stdcall(functions.lua_pushstring, esi, message)
	assembler:call_stdcall(functions.lua_pushcclosure, esi, getinfo, 0)
	assembler:call_stdcall(functions.lua_pushvalue, esi, LUA_GLOBALSINDEX)
	assembler:call_stdcall(functions.lua_pcall, esi, 3, 1, 0)
	assembler:test(eax, eax)
	assembler:jne("restore")
	assembler:call_stdcall(functions.lua_type, esi, -1)
	assembler:cmp(eax, luajit_abi.LUA_TSTRING)
	assembler:jne("restore")
	assembler:lea(esp, saved_registers)
	assembler:pop(edi)
	assembler:pop(esi)
	assembler:pop(ebx)
	assembler:pop(ebp)
	assembler:ret()
	assembler:label("restore")
	assembler:call_stdcall(functions.lua_settop, esi, ebx)
	assembler:label("builder")
	assembler:lea(esp, saved_registers)
	assembler:mov(ecx, esi)
	assembler:mov(edx, edi)
	assembler:pop(edi)
	assembler:pop(esi)
	assembler:pop(ebx)
	assembler:pop(ebp)
	assembler:jmp(builder)
end

---Writes the stub, the formatter's chunk name and its source into new executable memory
---@param functions table<string, number> lua51.dll exports by name
---@param getinfo number debug.getinfo's C function
---@param formatter_source string
---@param builder number where the stub falls back to
---@return number stub
function error_paths.build(functions, getinfo, formatter_source, builder)
	local data = FORMATTER_CHUNK_NAME .. formatter_source
	local size = CODE_BYTES + #data
	local memory = assert(win32.allocate(size), "VirtualAlloc failed")
	local base = win32.address_of(memory)
	local formatter = {
		chunk_name = base + CODE_BYTES,
		source = base + CODE_BYTES + #FORMATTER_CHUNK_NAME,
		size = #formatter_source,
	}
	local assembler = x86.new_assembler(base)
	emit_stub(assembler, functions, getinfo, formatter, builder)
	local code = assembler:finish()
	assert(#code <= CODE_BYTES, "stub longer than its space")
	ffi.copy(memory, code, #code)
	ffi.copy(memory + CODE_BYTES, data, #data)
	assert(win32.make_executable(memory, size), "VirtualProtect failed on the stub")
	return base
end

---Points the logger's call at the stub, once per process: later Lua states find the marker and leave it
---@return string outcome for the log
function error_paths.install()
	local installed = win32.get_process_variable(MARKER)
	if installed then return "already installed, stub at 0x" .. installed end
	local module = ffi.C.GetModuleHandleA(nil)
	local builder, call = error_paths.locate(win32.open_image(module, win32.address_of(module)))
	local formatter_source = assert(ModTextFileGetContent(FORMATTER_PATH), FORMATTER_PATH .. " unreadable")
	local stub = error_paths.build(error_paths.stub_functions(), error_paths.getinfo_function(), formatter_source, builder)
	assert(win32.write_protected_dword(call + 1, stub - (call + CALL_BYTES)), "VirtualProtect failed on the call")
	win32.set_process_variable(MARKER, ("%x"):format(stub))
	return ("call at 0x%x now goes to 0x%x instead of the builder at 0x%x"):format(call, stub, builder)
end

return error_paths
