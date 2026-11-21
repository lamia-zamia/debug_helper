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
}

return luajit_abi
