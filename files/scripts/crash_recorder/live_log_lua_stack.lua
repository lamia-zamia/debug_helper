-- The Lua stack of the lua_State a fault inside lua51.dll (or LuaJIT's exit) was working on: how full it is, its top
-- slots, and every string in the top window with how often it repeats there. A leak that leaves one error message
-- per failed call then reads as one line with a count. LuaJIT interns strings, so equal text means an equal GCstr
-- pointer and the count compares pointers. Everything is read through ReadProcessMemory and nothing calls lua51.dll:
-- at a fault the state may be mid-GC or freed. Offsets are the shipped lua51.dll's (LuaJIT 2.0.4, x86), with the
-- instructions that prove them in docs/research/native-crashes.md of the decompile project.
local ffi = require("ffi")
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module
local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module
local luajit_abi = dofile_once("mods/debug_helper/files/scripts/shared/luajit_abi.lua") ---@type luajit_abi_module
local minidump = dofile_once("mods/debug_helper/files/scripts/crash_recorder/minidump.lua") ---@type crash_recorder_minidump_module
local live_log_text = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_text.lua") ---@type crash_live_log_text_module
local live_log_native = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_native.lua") ---@type crash_live_log_native_module

local eax, ecx, edx, ebx = x86.eax, x86.ecx, x86.edx, x86.ebx
local esi, ebp = x86.esi, x86.ebp
local at, at_address = x86.at, x86.at_address

local DWORD_BYTES, DWORD_SHIFT = 4, 2
local SLOT_BYTES, SLOT_SHIFT = 8, 3
local SLOT_TAG = 4
local TAG_NIL, TAG_STRING = -1, -5 -- ~0, ~4
local LAST_NUMBER_TAG = -14 -- a tag at or below 0xFFFFFFF2 is a double's high word (or a frame link's PC)
local THREAD_TYPE = 6
local SLOT_ALIGNMENT_MASK = SLOT_BYTES - 1
-- lj_state_resizestack allocates the usable slots plus 6 (1 + LJ_STACK_EXTRA) and sets maxstack below those 6
local RESERVED_SLOTS = 6
local MIN_STACK_SLOTS = 45 -- what lj_state_init allocates
local MAX_STACK_SLOTS = 0x20000 -- above LuaJIT's growth limit (0xffe2 plus one last resize)
local UNWOUND_SLOTS = 2 -- what err_unwind leaves before LuaJIT's panic: the bottom frame and the error message
local REGISTER_CANDIDATES = { minidump.CONTEXT_EBX, minidump.CONTEXT_ESI, minidump.CONTEXT_EDI, minidump.CONTEXT_EBP }
local STACK_CANDIDATE_DWORDS = 64
local TOP_SLOTS = 10
local WINDOW_SLOTS = 200
local MAX_STRINGS = 12
local TEXT_LIMIT = 160
local STRING_HEADER_BYTES = luajit_abi.STRING_TEXT
-- Type names indexed by ~tag, as lua_type's lookup constant 0x75a0698042110 orders them
local TYPE_NAMES = {
	[0] = "nil",
	"false",
	"true",
	"lightuserdata",
	"string",
	"upvalue",
	"thread",
	"prototype",
	"function",
	"trace",
	"cdata",
	"table",
	"userdata",
}
local TYPE_COUNT = #TYPE_NAMES + 1
local TYPE_NAME_BYTES, TYPE_NAME_SHIFT = 16, 4
-- Scratch: the window's slot count and end, a GCstr header, its text, the type names, then the window's slots
local SCRATCH_COUNT = 0
local SCRATCH_WINDOW_END = SCRATCH_COUNT + DWORD_BYTES
local SCRATCH_STRING = SCRATCH_WINDOW_END + DWORD_BYTES
local SCRATCH_TEXT = SCRATCH_STRING + STRING_HEADER_BYTES
local SCRATCH_TYPES = SCRATCH_TEXT + TEXT_LIMIT + DWORD_BYTES
local SCRATCH_SLOTS = SCRATCH_TYPES + TYPE_COUNT * TYPE_NAME_BYTES

---@class crash_live_log_lua_stack_module
local live_log_lua_stack = {
	SCRATCH_BYTES = SCRATCH_SLOTS + WINDOW_SLOTS * SLOT_BYTES,
	TEXT_BYTES = 5 * 1024, -- ten slot lines and twelve string lines of at most 160 characters each
	LITERALS = {
		lua_stack_title = "\r\nLua stack of the lua_State at ",
		lua_slots_used = "  Slots in use: ",
		lua_gettop = ", in the current frame (lua_gettop): ",
		lua_stack_slots = ", stack size: ",
		lua_top_slots = "  Top slots, newest first:\r\n",
		lua_window = "  Strings in the top ",
		lua_window_end = " slots, by count:\r\n",
		lua_count = " x",
		lua_more_strings = "  (more distinct strings not listed)\r\n",
		lua_no_strings = "  none\r\n",
		lua_unreadable = "  (stack memory unreadable)\r\n",
		lua_bad_string = "<unreadable string>",
		lua_truncated = "... (",
		lua_bytes = " bytes)",
		lua_number = "number (or a frame link)",
		lua_unknown_tag = "unknown tag",
		lua_unwound = "  LuaJIT unwound this stack before its panic; the slots below are what it held at its highest:\r\n",
		lua_no_state = "\r\nNo lua_State found in EBX, ESI, EDI, EBP or the top of the stack\r\n",
	},
}

---@class crash_live_log_lua_scratch
---@field count number
---@field window_end number
---@field string number
---@field text number
---@field types number
---@field slots number

---Addresses in the section's scratch
---@param scratch number
---@return crash_live_log_lua_scratch
local function scratch_of(scratch)
	return {
		count = scratch + SCRATCH_COUNT,
		window_end = scratch + SCRATCH_WINDOW_END,
		string = scratch + SCRATCH_STRING,
		text = scratch + SCRATCH_TEXT,
		types = scratch + SCRATCH_TYPES,
		slots = scratch + SCRATCH_SLOTS,
	}
end

---Writes the fixed-width type names into the scratch, at install
---@param scratch number
function live_log_lua_stack.prepare(scratch)
	local types = ffi.cast("uint8_t*", scratch_of(scratch).types)
	for index = 0, TYPE_COUNT - 1 do
		local name = TYPE_NAMES[index]
		ffi.copy(types + index * TYPE_NAME_BYTES, name .. "\0", #name + 1)
	end
end

---EAX is a candidate pointer. Returns it in EAX when its header reads as a live LuaJIT thread, otherwise zero; the
---header stays in the scratch. A thread's type byte, then stack < base <= top <= maxstack with whole slots, a stack
---size LuaJIT can have, and maxstack exactly where lj_state_resizestack puts it for that size.
---@param context crash_live_log_context
---@return number entry_address
local function emit_state_check(context)
	local assembler = context.assembler
	local header = context.state.lua_header
	local entry = assembler:begin_routine()
	live_log_native.emit_pointer_check(assembler, "reject")
	assembler:push(eax)
	assembler:call_stdcall(context.read_memory, win32.CURRENT_PROCESS, eax, header, live_log_native.LUA_STATE_HEADER_BYTES, 0)
	assembler:test(eax, eax)
	assembler:pop(eax)
	assembler:je("reject")
	assembler:mov(ecx, header)
	assembler:cmp(x86.byte_at(ecx, luajit_abi.LUA_STATE_TYPE), THREAD_TYPE)
	assembler:jne("reject")
	local ordered = {
		{ luajit_abi.LUA_STATE_STACK, luajit_abi.LUA_STATE_BASE, "jae" },
		{ luajit_abi.LUA_STATE_BASE, luajit_abi.LUA_STATE_TOP, "ja" },
		{ luajit_abi.LUA_STATE_TOP, luajit_abi.LUA_STATE_MAX_STACK, "ja" },
	}
	for _, pair in ipairs(ordered) do
		assembler:mov(edx, at(ecx, pair[1]))
		assembler:cmp(edx, at(ecx, pair[2]))
		assembler[pair[3]](assembler, "reject")
	end
	assembler:sub(edx, at(ecx, luajit_abi.LUA_STATE_STACK))
	assembler:and_(edx, SLOT_ALIGNMENT_MASK)
	assembler:jne("reject")
	assembler:mov(edx, at(ecx, luajit_abi.LUA_STATE_STACK_SLOTS))
	assembler:cmp(edx, MIN_STACK_SLOTS)
	assembler:jb("reject")
	assembler:cmp(edx, MAX_STACK_SLOTS)
	assembler:ja("reject")
	assembler:sub(edx, RESERVED_SLOTS)
	assembler:shl(edx, SLOT_SHIFT)
	assembler:add(edx, at(ecx, luajit_abi.LUA_STATE_STACK))
	assembler:cmp(edx, at(ecx, luajit_abi.LUA_STATE_MAX_STACK))
	assembler:jne("reject")
	assembler:ret()
	assembler:label("reject")
	assembler:xor(eax, eax)
	assembler:ret()
	return entry
end

---Returns in EAX the first candidate that passes the check: EBX, ESI, EDI and EBP at the fault, then the first
---dwords of the saved stack. Zero when none does.
---@param context crash_live_log_context
---@param check number
---@return number entry_address
local function emit_find_state(context, check)
	local assembler, dump = context.assembler, context.dump
	local entry = assembler:begin_routine()
	for index, register in ipairs(REGISTER_CANDIDATES) do
		assembler:mov(eax, at_address(dump.context + register))
		assembler:call(check)
		assembler:test(eax, eax)
		assembler:je("next_register_" .. index)
		assembler:ret()
		assembler:label("next_register_" .. index)
	end
	assembler:mov(ecx, at_address(dump.thread + minidump.THREAD_STACK_SIZE))
	assembler:shr(ecx, DWORD_SHIFT)
	assembler:limit_unsigned(ecx, STACK_CANDIDATE_DWORDS, "scan_limit")
	assembler:mov(esi, dump.stack)
	assembler:label("scan")
	assembler:test(ecx, ecx)
	assembler:je("missing")
	assembler:push(ecx)
	assembler:push(esi)
	assembler:mov(eax, at(esi))
	assembler:call(check)
	assembler:pop(esi)
	assembler:pop(ecx)
	assembler:test(eax, eax)
	assembler:jne("found")
	assembler:add(esi, DWORD_BYTES)
	assembler:dec(ecx)
	assembler:jmp("scan")
	assembler:label("missing")
	assembler:xor(eax, eax)
	assembler:label("found")
	assembler:ret()
	return entry
end

---EAX is a GCstr pointer. Prints its text quoted, cut at 160 bytes with the full length noted.
---@param context crash_live_log_context
---@param scratch crash_live_log_lua_scratch
---@return number entry_address
local function emit_string(context, scratch)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local text_copy = live_log_text.emit_source(assembler, TEXT_LIMIT + 1)
	local entry = assembler:begin_routine()
	assembler:push(eax)
	assembler:call_stdcall(context.read_memory, win32.CURRENT_PROCESS, eax, scratch.string, STRING_HEADER_BYTES, 0)
	assembler:pop(edx)
	assembler:test(eax, eax)
	assembler:jne("header_read")
	write.text(literals.lua_bad_string)
	assembler:ret()
	assembler:label("header_read")
	assembler:mov(ecx, at_address(scratch.string + luajit_abi.STRING_LENGTH))
	assembler:push(ecx)
	assembler:limit_unsigned(ecx, TEXT_LIMIT, "length")
	assembler:mov(x86.byte_at(ecx, scratch.text), 0)
	assembler:test(ecx, ecx)
	assembler:je("print")
	assembler:add(edx, luajit_abi.STRING_TEXT)
	assembler:call_stdcall(context.read_memory, win32.CURRENT_PROCESS, edx, scratch.text, ecx, 0)
	assembler:test(eax, eax)
	assembler:jne("print")
	assembler:pop(ecx)
	write.text(literals.lua_bad_string)
	assembler:ret()
	assembler:label("print")
	write.character('"')
	assembler:mov(esi, scratch.text)
	assembler:call(text_copy)
	write.character('"')
	assembler:pop(ecx)
	assembler:cmp(ecx, TEXT_LIMIT)
	assembler:jbe("done")
	assembler:push(ecx)
	write.text(literals.lua_truncated)
	assembler:pop(eax)
	assembler:call(context.decimal)
	write.text(literals.lua_bytes)
	assembler:label("done")
	assembler:ret()
	return entry
end

---ESI is a saved slot. Prints a string's text, otherwise the value's type only.
---@param context crash_live_log_context
---@param scratch crash_live_log_lua_scratch
---@param print_string number
---@return number entry_address
local function emit_value(context, scratch, print_string)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local entry = assembler:begin_routine()
	assembler:mov(eax, at(esi, SLOT_TAG))
	assembler:cmp(eax, TAG_STRING)
	assembler:jne("not_string")
	assembler:mov(eax, at(esi))
	assembler:jmp(print_string)
	assembler:label("not_string")
	assembler:cmp(eax, LAST_NUMBER_TAG)
	assembler:ja("tagged")
	write.text(literals.lua_number)
	assembler:ret()
	assembler:label("tagged")
	assembler:not_(eax)
	assembler:cmp(eax, TYPE_COUNT)
	assembler:jb("named")
	write.text(literals.lua_unknown_tag)
	assembler:ret()
	assembler:label("named")
	assembler:shl(eax, TYPE_NAME_SHIFT)
	assembler:lea(esi, at(eax, scratch.types))
	assembler:call(context.copy)
	assembler:ret()
	return entry
end

---Puts the address of the saved slot with index EBX in ESI
---@param assembler x86_assembler
---@param scratch crash_live_log_lua_scratch
local function emit_slot_address(assembler, scratch)
	assembler:mov(esi, ebx)
	assembler:shl(esi, SLOT_SHIFT)
	assembler:add(esi, scratch.slots)
end

---Returns in EAX the end of the highest slot that is not nil, searching down from the end of the stack's allocation
---to its top. lj_state_resizestack sets every slot it adds to nil (lua51+0x3e290..0x3e2aa), so that is the highest
---the stack ever reached. Returns the top when nothing above it is set or the memory cannot be read.
---@param context crash_live_log_context
---@param scratch crash_live_log_lua_scratch
---@return number entry_address
local function emit_high_water(context, scratch)
	local assembler = context.assembler
	local header = context.state.lua_header
	local entry = assembler:begin_routine()
	assembler:push(ebx)
	assembler:push(ebp)
	assembler:push(esi)
	assembler:mov(ebx, at_address(header + luajit_abi.LUA_STATE_STACK_SLOTS))
	assembler:shl(ebx, SLOT_SHIFT)
	assembler:add(ebx, at_address(header + luajit_abi.LUA_STATE_STACK))
	-- EBX is the end of the chunk to read, ESI its size and EBP the slot being looked at in it
	local next_chunk = assembler:here()
	assembler:mov(esi, ebx)
	assembler:sub(esi, at_address(header + luajit_abi.LUA_STATE_TOP))
	assembler:jbe("at_top")
	assembler:limit_unsigned(esi, WINDOW_SLOTS * SLOT_BYTES, "chunk")
	assembler:mov(eax, ebx)
	assembler:sub(eax, esi)
	assembler:call_stdcall(context.read_memory, win32.CURRENT_PROCESS, eax, scratch.slots, esi, 0)
	assembler:test(eax, eax)
	assembler:je("at_top")
	assembler:mov(ebp, esi)
	assembler:label("scan")
	assembler:sub(ebp, SLOT_BYTES)
	assembler:jb("lower_chunk")
	assembler:cmp(at(ebp, scratch.slots + SLOT_TAG), TAG_NIL)
	assembler:je("scan")
	assembler:mov(eax, ebx)
	assembler:sub(eax, esi)
	assembler:add(eax, ebp)
	assembler:add(eax, SLOT_BYTES)
	assembler:jmp("done")
	assembler:label("lower_chunk")
	assembler:sub(ebx, esi)
	assembler:jmp(next_chunk)
	assembler:label("at_top")
	assembler:mov(eax, at_address(header + luajit_abi.LUA_STATE_TOP))
	assembler:label("done")
	assembler:pop(esi)
	assembler:pop(ebp)
	assembler:pop(ebx)
	assembler:ret()
	return entry
end

---Picks the window's end: the top, or after LuaJIT's panic the high-water mark. The panic comes after err_unwind
---has reset the stack to the error message alone, but the slots above stay in memory as the failed calls left them.
---@param context crash_live_log_context
---@param scratch crash_live_log_lua_scratch
---@param high_water number
---@return number entry_address
local function emit_window_end(context, scratch, high_water)
	local assembler = context.assembler
	local header = context.state.lua_header
	local entry = assembler:begin_routine()
	assembler:mov(eax, at_address(header + luajit_abi.LUA_STATE_TOP))
	assembler:cmp(at_address(context.dump.exception + minidump.EXCEPTION_CODE), minidump.LUA_EXIT)
	assembler:jne("done")
	assembler:mov(ecx, eax)
	assembler:sub(ecx, at_address(header + luajit_abi.LUA_STATE_STACK))
	assembler:cmp(ecx, UNWOUND_SLOTS * SLOT_BYTES)
	assembler:ja("done")
	assembler:call(high_water)
	assembler:cmp(eax, at_address(header + luajit_abi.LUA_STATE_TOP))
	assembler:je("done")
	assembler:push(eax)
	context.write.text(context.literals.lua_unwound)
	assembler:pop(eax)
	assembler:label("done")
	assembler:mov(at_address(scratch.window_end), eax)
	assembler:ret()
	return entry
end

---Copies the slots below the window's end, at most 200, into the scratch. Returns zero in EAX when there are none
---or they cannot be read.
---@param context crash_live_log_context
---@param scratch crash_live_log_lua_scratch
---@param window_end number
---@return number entry_address
local function emit_read_window(context, scratch, window_end)
	local assembler = context.assembler
	local header = context.state.lua_header
	local entry = assembler:begin_routine()
	assembler:call(window_end)
	assembler:mov(ecx, at_address(scratch.window_end))
	assembler:sub(ecx, at_address(header + luajit_abi.LUA_STATE_STACK))
	assembler:shr(ecx, SLOT_SHIFT)
	assembler:limit_unsigned(ecx, WINDOW_SLOTS, "window")
	assembler:mov(at_address(scratch.count), ecx)
	assembler:xor(eax, eax)
	assembler:test(ecx, ecx)
	assembler:je("done")
	assembler:shl(ecx, SLOT_SHIFT)
	assembler:mov(eax, at_address(scratch.window_end))
	assembler:sub(eax, ecx)
	assembler:call_stdcall(context.read_memory, win32.CURRENT_PROCESS, eax, scratch.slots, ecx, 0)
	assembler:test(eax, eax)
	assembler:jne("done")
	context.write.text(context.literals.lua_unreadable)
	assembler:xor(eax, eax)
	assembler:label("done")
	assembler:ret()
	return entry
end

---Prints the ten newest slots as -1, -2 and so on
---@param context crash_live_log_context
---@param scratch crash_live_log_lua_scratch
---@param print_value number
---@return number entry_address
local function emit_top_slots(context, scratch, print_value)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local entry = assembler:begin_routine()
	write.text(literals.lua_top_slots)
	assembler:push(ebx)
	assembler:push(ebp)
	assembler:mov(ebx, at_address(scratch.count))
	assembler:mov(ebp, 1)
	local next_slot = assembler:here()
	assembler:test(ebx, ebx)
	assembler:je("done")
	assembler:cmp(ebp, TOP_SLOTS)
	assembler:ja("done")
	assembler:dec(ebx)
	write.text(literals.indent)
	write.character("-")
	write.decimal(ebp)
	write.text(literals.indent)
	emit_slot_address(assembler, scratch)
	assembler:call(print_value)
	write.text(literals.newline)
	assembler:inc(ebp)
	assembler:jmp(next_slot)
	assembler:label("done")
	assembler:pop(ebp)
	assembler:pop(ebx)
	assembler:ret()
	return entry
end

---EAX is a GCstr pointer and EBX a slot index. Sets ECX when a newer slot in the window holds the same string.
---@param context crash_live_log_context
---@param scratch crash_live_log_lua_scratch
---@return number entry_address
local function emit_seen_newer(context, scratch)
	local assembler = context.assembler
	local entry = assembler:begin_routine()
	assembler:lea(ecx, at(ebx, 1))
	assembler:label("next")
	assembler:cmp(ecx, at_address(scratch.count))
	assembler:jae("unseen")
	assembler:mov(edx, ecx)
	assembler:shl(edx, SLOT_SHIFT)
	assembler:add(edx, scratch.slots)
	assembler:inc(ecx)
	assembler:cmp(at(edx, SLOT_TAG), TAG_STRING)
	assembler:jne("next")
	assembler:cmp(eax, at(edx))
	assembler:jne("next")
	assembler:ret()
	assembler:label("unseen")
	assembler:xor(ecx, ecx)
	assembler:ret()
	return entry
end

---EAX is a GCstr pointer first seen at slot EBX. Prints it with how many slots from EBX down hold it.
---@param context crash_live_log_context
---@param scratch crash_live_log_lua_scratch
---@param print_string number
---@return number entry_address
local function emit_string_count(context, scratch, print_string)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local entry = assembler:begin_routine()
	emit_slot_address(assembler, scratch)
	assembler:lea(edx, at(ebx, 1))
	assembler:xor(ecx, ecx)
	assembler:label("next")
	assembler:cmp(at(esi, SLOT_TAG), TAG_STRING)
	assembler:jne("other")
	assembler:cmp(eax, at(esi))
	assembler:jne("other")
	assembler:inc(ecx)
	assembler:label("other")
	assembler:sub(esi, SLOT_BYTES)
	assembler:dec(edx)
	assembler:jne("next")
	assembler:push(ecx)
	assembler:push(eax)
	write.text(literals.indent)
	assembler:pop(eax)
	assembler:call(print_string)
	write.text(literals.lua_count)
	assembler:pop(eax)
	assembler:call(context.decimal)
	write.text(literals.newline)
	assembler:ret()
	return entry
end

---Lists each distinct string in the window once, newest first, with its count
---@param context crash_live_log_context
---@param scratch crash_live_log_lua_scratch
---@param seen_newer number
---@param string_count number
---@return number entry_address
local function emit_strings(context, scratch, seen_newer, string_count)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local entry = assembler:begin_routine()
	write.text(literals.lua_window)
	write.decimal(at_address(scratch.count))
	write.text(literals.lua_window_end)
	assembler:push(ebx)
	assembler:push(ebp)
	assembler:mov(ebx, at_address(scratch.count))
	assembler:xor(ebp, ebp)
	local next_slot = assembler:here()
	assembler:test(ebx, ebx)
	assembler:je("finished")
	assembler:dec(ebx)
	emit_slot_address(assembler, scratch)
	assembler:cmp(at(esi, SLOT_TAG), TAG_STRING)
	assembler:jne("skip")
	assembler:mov(eax, at(esi))
	assembler:call(seen_newer)
	assembler:test(ecx, ecx)
	assembler:jne("skip")
	assembler:cmp(ebp, MAX_STRINGS)
	assembler:jae("more")
	assembler:call(string_count)
	assembler:inc(ebp)
	assembler:label("skip")
	assembler:jmp(next_slot)
	assembler:label("more")
	write.text(literals.lua_more_strings)
	assembler:label("finished")
	assembler:test(ebp, ebp)
	assembler:jne("done")
	write.text(literals.lua_no_strings)
	assembler:label("done")
	assembler:pop(ebp)
	assembler:pop(ebx)
	assembler:ret()
	return entry
end

---Prints the found state's address, fill level and stack size. EAX is the state; its header is in the scratch.
---@param context crash_live_log_context
local function emit_summary(context)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local header = context.state.lua_header
	assembler:push(ebx)
	assembler:mov(ebx, eax)
	write.text(literals.lua_stack_title)
	write.hex(ebx)
	assembler:pop(ebx)
	write.text(literals.newline)
	write.text(literals.lua_slots_used)
	for _, bottom in ipairs({ luajit_abi.LUA_STATE_STACK, luajit_abi.LUA_STATE_BASE }) do
		assembler:mov(eax, at_address(header + luajit_abi.LUA_STATE_TOP))
		assembler:sub(eax, at_address(header + bottom))
		assembler:shr(eax, SLOT_SHIFT)
		assembler:call(context.decimal)
		if bottom == luajit_abi.LUA_STATE_STACK then write.text(literals.lua_gettop) end
	end
	write.text(literals.lua_stack_slots)
	write.decimal(at_address(header + luajit_abi.LUA_STATE_STACK_SLOTS))
	write.text(literals.newline)
end

---Emits the section. It runs when the fault is LuaJIT's exit or its address lies in lua51.dll.
---@param context crash_live_log_context
---@return number entry_address
function live_log_lua_stack.emit(context)
	local assembler, state = context.assembler, context.state
	local exception = context.dump.exception
	local scratch = scratch_of(state.lua_stack)
	local check = emit_state_check(context)
	local find_state = emit_find_state(context, check)
	local print_string = emit_string(context, scratch)
	local print_value = emit_value(context, scratch, print_string)
	local high_water = emit_high_water(context, scratch)
	local window_end = emit_window_end(context, scratch, high_water)
	local read_window = emit_read_window(context, scratch, window_end)
	local top_slots = emit_top_slots(context, scratch, print_value)
	local seen_newer = emit_seen_newer(context, scratch)
	local string_count = emit_string_count(context, scratch, print_string)
	local strings = emit_strings(context, scratch, seen_newer, string_count)
	local entry = assembler:begin_routine()
	assembler:cmp(at_address(exception + minidump.EXCEPTION_CODE), minidump.LUA_EXIT)
	assembler:je("search")
	if state.lua_base and state.lua_size then
		assembler:mov(eax, at_address(exception + minidump.EXCEPTION_ADDRESS))
		assembler:sub(eax, state.lua_base)
		assembler:cmp(eax, state.lua_size)
		assembler:jb("search")
	end
	assembler:ret()
	assembler:label("search")
	assembler:call(find_state)
	assembler:test(eax, eax)
	assembler:jne("found")
	context.write.text(context.literals.lua_no_state)
	assembler:ret()
	assembler:label("found")
	emit_summary(context)
	assembler:call(read_window)
	assembler:test(eax, eax)
	assembler:je("done")
	assembler:call(top_slots)
	assembler:call(strings)
	assembler:label("done")
	assembler:ret()
	return entry
end

return live_log_lua_stack
