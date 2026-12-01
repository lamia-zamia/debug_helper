-- LuaJIT 2.0 C API values and lua_Debug field offsets on x86, for machine code that calls lua51.dll directly.

---@class luajit_abi_module
local luajit_abi = {
	LUA_TNUMBER = 3,
	LUA_TSTRING = 4,
	LUA_TFUNCTION = 6,
	-- luaJIT_setmode modes, all with LUAJIT_MODE_ENGINE (0) or LUAJIT_MODE_WRAPCFUNC as the mode number
	LUAJIT_MODE_OFF = 0,
	LUAJIT_MODE_ON = 0x100,
	LUAJIT_MODE_FLUSH = 0x200,
	LUAJIT_MODE_WRAPCFUNC = 0x10,
	-- lua_Debug fields; the struct is 100 bytes
	LUA_DEBUG_EVENT = 0,
	LUA_DEBUG_WHAT = 12,
	LUA_DEBUG_SOURCE = 16,
	LUA_DEBUG_CURRENT_LINE = 20,
	LUA_DEBUG_LINE_DEFINED = 28,
	LUA_DEBUG_FRAME_SLOT = 96, -- i_ci, private to LuaJIT
	-- Internal structs of the shipped lua51.dll (2.0.4, x86), measured: docs/luajit.md in the repo root
	LUA_STATE_SIZE = 48,
	LUA_STATE_TYPE = 5, -- byte: 6 for a thread
	LUA_STATE_GLOBAL = 8,
	LUA_STATE_BASE = 16,
	LUA_STATE_TOP = 20,
	LUA_STATE_MAX_STACK = 24, -- the end of the usable slots; 6 reserved slots follow
	LUA_STATE_STACK = 28,
	LUA_STATE_STACK_SLOTS = 44,
	GLOBAL_HOOK_FUNCTION = 0xC0,
	GLOBAL_VMSTATE = 0xCC,
	GLOBAL_JIT_BASE = 0xDC,
	VMSTATE_INTERPRETER = -1,
	VMSTATE_C = -2,
	VMSTATE_GC = -3,
	FUNCTION_TYPE = 5, -- byte: 8 for a function, 7 for a prototype, 4 for a string
	FUNCTION_FFID = 6, -- byte: 0 Lua, 1 plain C, more for a builtin
	FUNCTION_PC = 16,
	FUNCTION_C_ADDRESS = 20,
	PROTO_SIZE = 64, -- the bytecode follows the prototype
	PROTO_CHUNK_NAME = 40,
	PROTO_FIRST_LINE = 44,
	STRING_LENGTH = 12,
	STRING_TEXT = 16,
}

return luajit_abi
