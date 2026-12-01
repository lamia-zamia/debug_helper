-- The native half of the report: the fault, the registers, the frame chain and LuaJIT's exit. Frames get named
-- from the sorted range tables live_log.prepare stores: start, limit and a pointer to the name.
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module
local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module
local luajit_abi = dofile_once("mods/debug_helper/files/scripts/shared/luajit_abi.lua") ---@type luajit_abi_module
local minidump = dofile_once("mods/debug_helper/files/scripts/crash_recorder/minidump.lua") ---@type crash_recorder_minidump_module
local live_log_text = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_text.lua") ---@type crash_live_log_text_module

local eax, ecx, edx, ebx = x86.eax, x86.ecx, x86.edx, x86.ebx
local esi, esp, ebp = x86.esi, x86.esp, x86.ebp
local at, at_address = x86.at, x86.at_address

local DWORD_BYTES, DWORD_SHIFT = 4, 2
local POINTER_ALIGNMENT_MASK = 3
local LOWEST_MAPPED_ADDRESS = 0x10000 -- Windows never maps the first 64 KiB, so lower pointers are near null
local ACCESS_READ, ACCESS_WRITE, ACCESS_EXECUTE = 0, 1, 8
local FIRST_FRAME, MAX_FRAMES = 1, 24
local FRAME_RECORD_BYTES = 8 -- a saved EBP, then the return address
local FRAME_RECORD_DWORDS = 2
local MAX_FRAME_DISTANCE = 0x100000 -- a default thread stack's size
local NO_ENTITY_BITS = -1 -- no entity ID converts to a double with every bit set
-- LuaJIT 2.0's lua_State: the GC type byte, then the top and base of its stack, then the stack's size in slots
local LUA_STATE_TYPE, LUA_STATE_THREAD_TYPE = 5, 6
local LUA_STATE_TOP, LUA_STATE_STACK, LUA_STATE_STACK_SIZE = 20, 28, 44
local LUA_STACK_TOP = -1
-- The call instructions a return address can follow: where the call starts, which bits of the dword read there
-- identify it, and what they must be
local CALL_RELATIVE, CALL_RELATIVE_BYTES = 0xE8, 5
local CALL_FORMS = {
	{ offset = -6, mask = 0xFFFF, value = 0x15FF }, -- call [address]
	{ offset = -6, mask = 0xF8FF, value = 0x90FF }, -- call [register + displacement32]
	{ offset = -4, mask = 0xF8FF0000, value = 0xD0FF0000 }, -- call register
	{ offset = -4, mask = 0xF8FF00, value = 0x50FF00 }, -- call [register + displacement8]
}
local LONGEST_CALL_FORM = 8 -- keeps every read above inside the executable

---@class crash_live_log_native_module
local live_log_native = {
	RANGE_BYTES = 12,
	RANGE_LIMIT = 4,
	RANGE_NAME = 8,
	-- The named-region table: a count, then slots of start, limit and an inline name
	REGION_SLOTS = 4, -- the history hook and the profiler's block
	REGION_BYTES = 48, -- start, limit and a 39-character name
	REGION_COUNT_BYTES = 4,
	REGION_LIMIT = 4,
	REGION_NAME = 8,
	LUA_STATE_HEADER_BYTES = 48,
}

---Skips to the label unless the fault is an access violation or in-page error that says what it accessed
---@param assembler x86_assembler
---@param parameter_count x86_operand
---@param code x86_operand
---@param skip string
function live_log_native.emit_skip_unless_access_fault(assembler, parameter_count, code, skip)
	assembler:cmp(parameter_count, minidump.ACCESS_PARAMETER_COUNT)
	assembler:jb(skip)
	assembler:cmp(code, minidump.ACCESS_VIOLATION)
	assembler:je("access_fault")
	assembler:cmp(code, minidump.IN_PAGE_ERROR)
	assembler:jne(skip)
	assembler:label("access_fault")
end

---Jumps to the label unless EAX is an aligned pointer above the unmapped low addresses
---@param assembler x86_assembler
---@param reject string
function live_log_native.emit_pointer_check(assembler, reject)
	assembler:test(x86.al, POINTER_ALIGNMENT_MASK)
	assembler:jne(reject)
	assembler:cmp(eax, LOWEST_MAPPED_ADDRESS)
	assembler:jb(reject)
end

---Finds the last range starting at or before EAX and checks its end.
---ECX is the table, EDX the count. Returns the matching row or zero in EAX.
---@param assembler x86_assembler
---@return number entry_address
function live_log_native.emit_find_range(assembler)
	local entry = assembler:begin_routine()
	assembler:push(ebx)
	assembler:push(esi)
	assembler:push(x86.edi)
	assembler:mov(ebx, ecx)
	assembler:mov(x86.edi, eax)
	assembler:xor(ecx, ecx)
	assembler:label("search")
	assembler:cmp(ecx, edx)
	assembler:jae("candidate")
	assembler:lea(eax, at(ecx))
	assembler:add(eax, edx)
	assembler:shr(eax, 1)
	assembler:imul(esi, eax, live_log_native.RANGE_BYTES)
	assembler:add(esi, ebx)
	assembler:cmp(x86.edi, at(esi))
	assembler:jb("lower")
	assembler:lea(ecx, at(eax, 1))
	assembler:jmp("search")
	assembler:label("lower")
	assembler:mov(edx, eax)
	assembler:jmp("search")
	assembler:label("candidate")
	assembler:test(ecx, ecx)
	assembler:je("miss")
	assembler:dec(ecx)
	assembler:imul(eax, ecx, live_log_native.RANGE_BYTES)
	assembler:add(eax, ebx)
	assembler:cmp(x86.edi, at(eax, live_log_native.RANGE_LIMIT))
	assembler:jb("done")
	assembler:label("miss")
	assembler:xor(eax, eax)
	assembler:label("done")
	assembler:pop(x86.edi)
	assembler:pop(esi)
	assembler:pop(ebx)
	assembler:ret()
	return entry
end

---Looks EAX up in one range table
---@param assembler x86_assembler
---@param find_range number
---@param table_address number
---@param count integer
function live_log_native.emit_find(assembler, find_range, table_address, count)
	assembler:mov(ecx, table_address)
	assembler:mov(edx, count)
	assembler:call(find_range)
end

---Names the function at the probe on top of the stack: its symbol, or the export before it with the distance.
---Ends at "module" when neither is known.
---@param context crash_live_log_context
---@param find_range number
---@param short_hex number
local function emit_function_name(context, find_range, short_hex)
	local assembler, state, write = context.assembler, context.state, context.write
	live_log_native.emit_find(assembler, find_range, state.symbols, state.symbol_count)
	assembler:test(eax, eax)
	assembler:je("export")
	assembler:mov(esi, at(eax, live_log_native.RANGE_NAME))
	assembler:call(context.copy)
	assembler:jmp("named")
	assembler:label("export")
	assembler:mov(eax, at(esp))
	live_log_native.emit_find(assembler, find_range, state.exports, state.export_count)
	assembler:test(eax, eax)
	assembler:je("module")
	assembler:push(eax)
	write.text(context.literals.nearest_export)
	assembler:mov(eax, at(esp))
	assembler:mov(esi, at(eax, live_log_native.RANGE_NAME))
	assembler:call(context.copy)
	write.character("+")
	assembler:pop(eax)
	assembler:mov(ecx, ebx)
	assembler:sub(ecx, at(eax))
	assembler:call(short_hex)
	assembler:label("named")
	write.text(context.literals.separator)
	assembler:label("module")
end

---Prints the address in EBX as a startup module plus offset, ending at "outside" when no module holds it
---@param context crash_live_log_context
---@param find_range number
local function emit_module_offset(context, find_range)
	local assembler, state, write = context.assembler, context.state, context.write
	assembler:mov(eax, ebx)
	live_log_native.emit_find(assembler, find_range, state.modules, state.module_count)
	assembler:test(eax, eax)
	assembler:je("outside")
	assembler:sub(ebx, at(eax))
	assembler:mov(esi, at(eax, live_log_native.RANGE_NAME))
	assembler:call(context.copy)
	write.character("+")
	write.hex(ebx)
	assembler:pop(ebx)
	assembler:ret()
end

---Prints the address in EBX as a named region plus offset, or as a bare address outside everything known
---@param context crash_live_log_context
local function emit_region_offset(context)
	local assembler, state, write = context.assembler, context.state, context.write
	assembler:mov(ecx, at_address(state.regions))
	assembler:mov(edx, state.regions + live_log_native.REGION_COUNT_BYTES)
	assembler:label("region")
	assembler:test(ecx, ecx)
	assembler:je("unknown")
	assembler:cmp(ebx, at(edx))
	assembler:jb("next_region")
	assembler:cmp(ebx, at(edx, live_log_native.REGION_LIMIT))
	assembler:jae("next_region")
	assembler:sub(ebx, at(edx))
	assembler:lea(esi, at(edx, live_log_native.REGION_NAME))
	assembler:call(context.copy)
	write.character("+")
	write.hex(ebx)
	assembler:pop(ebx)
	assembler:ret()
	assembler:label("next_region")
	assembler:add(edx, live_log_native.REGION_BYTES)
	assembler:dec(ecx)
	assembler:jmp("region")
	assembler:label("unknown")
	write.hex(ebx)
	write.text(context.literals.outside_module)
	assembler:pop(ebx)
	assembler:ret()
end

---Writes a named native location, falling back to a module offset or an address.
---EAX is the symbol probe and EDX is the original address (callers probe return address - 1).
---A DLL export only says which exported function comes before the address, so it is printed with its offset.
---@param context crash_live_log_context
---@param find_range number
---@param short_hex number
---@return number entry_address
function live_log_native.emit_native_location(context, find_range, short_hex)
	local assembler = context.assembler
	local entry = assembler:begin_routine()
	assembler:push(ebx)
	assembler:mov(ebx, edx)
	assembler:push(eax)
	emit_function_name(context, find_range, short_hex)
	assembler:add(esp, DWORD_BYTES)
	emit_module_offset(context, find_range)
	assembler:label("outside")
	emit_region_offset(context)
	return entry
end

---Prints the general registers of the faulting thread
---@param context crash_live_log_context
---@return number entry_address
function live_log_native.emit_registers(context)
	local assembler, state, write = context.assembler, context.state, context.write
	local entry = assembler:begin_routine()
	write.text(context.literals.registers)
	for index, register in ipairs(minidump.CONTEXT_REGISTERS) do
		write.text(state.register_names[index])
		write.hex(at_address(context.dump.context + register.offset))
	end
	write.text(context.literals.newline)
	assembler:ret()
	return entry
end

---Adds what an access violation tried to do and where
---@param context crash_live_log_context
local function emit_access_line(context)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local exception = context.dump.exception
	live_log_native.emit_skip_unless_access_fault(
		assembler,
		at_address(exception + minidump.EXCEPTION_PARAMETER_COUNT),
		at_address(exception + minidump.EXCEPTION_CODE),
		"done"
	)
	local operation, accessed =
		exception + minidump.EXCEPTION_PARAMETERS, exception + minidump.EXCEPTION_PARAMETERS + minidump.EXCEPTION_PARAMETER_BYTES
	assembler:mov(eax, at_address(operation))
	local accesses = {
		{ operation = ACCESS_READ, text = literals.read },
		{ operation = ACCESS_WRITE, text = literals.write },
		{ operation = ACCESS_EXECUTE, text = literals.execute },
	}
	for _, access in ipairs(accesses) do
		assembler:mov(esi, access.text)
		assembler:cmp(eax, access.operation)
		assembler:je("access_address")
	end
	assembler:mov(esi, literals.access)
	assembler:label("access_address")
	assembler:call(context.copy)
	write.hex(at_address(accessed))
	assembler:cmp(at_address(accessed), LOWEST_MAPPED_ADDRESS)
	assembler:jae("end_access")
	write.text(literals.near_null)
	assembler:label("end_access")
	write.text(literals.newline)
	assembler:label("done")
end

---Says whether the fault happened on the main thread
---@param context crash_live_log_context
local function emit_thread_line(context)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local thread_id = at_address(context.dump.thread + minidump.THREAD_ID)
	assembler:cmp(thread_id, context.state.main_thread)
	assembler:jne("worker")
	write.text(literals.fault_on_main)
	assembler:jmp("thread_done")
	assembler:label("worker")
	write.text(literals.fault_on_thread)
	write.decimal(thread_id)
	write.text(literals.not_main)
	assembler:label("thread_done")
end

---Prints the entity the engine was updating, from the global GetUpdatedEntityID returns
---@param context crash_live_log_context
---@param updated_entity number
local function emit_entity_line(context, updated_entity)
	local assembler, literals, write = context.assembler, context.literals, context.write
	write.text(literals.entity)
	assembler:cmp(at_address(updated_entity), 0)
	assembler:jl("none") -- systems reset it to -1 between components
	write.decimal(at_address(updated_entity))
	assembler:jmp("entity_done")
	assembler:label("none")
	write.text(literals.no_entity)
	assembler:label("entity_done")
	write.text(literals.newline)
end

---Adds Windows' fault description and a readable access address. EBX holds the fault's name literal.
---@param context crash_live_log_context
---@param native_location number
---@param lua_exit number
---@param lua_stack number the Lua stack section, which decides itself whether the fault concerns LuaJIT
---@return number entry_address
function live_log_native.emit_fault(context, native_location, lua_exit, lua_stack)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local exception = context.dump.exception
	local entry = assembler:begin_routine()
	write.text(literals.title)
	assembler:mov(esi, ebx)
	assembler:call(context.copy)
	write.text(literals.code)
	assembler:mov(ecx, at_address(exception + minidump.EXCEPTION_CODE))
	assembler:call(context.hex)
	write.text(literals.address)
	assembler:mov(eax, at_address(exception + minidump.EXCEPTION_ADDRESS))
	assembler:mov(edx, eax)
	assembler:call(native_location)
	write.text(literals.newline)
	emit_access_line(context)
	emit_thread_line(context)
	local updated_entity = context.state.updated_entity
	if updated_entity then emit_entity_line(context, updated_entity) end
	assembler:cmp(at_address(exception + minidump.EXCEPTION_CODE), minidump.LUA_EXIT)
	assembler:jne("not_lua_exit")
	assembler:call(lua_exit)
	assembler:label("not_lua_exit")
	assembler:call(lua_stack)
	assembler:ret()
	return entry
end

---EAX is a candidate pointer. Returns it in EAX when its header reads as a Lua thread, otherwise zero.
---@param context crash_live_log_context
---@return number entry_address
local function emit_lua_state_check(context)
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
	assembler:cmp(x86.byte_at(ecx, LUA_STATE_TYPE), LUA_STATE_THREAD_TYPE)
	assembler:jne("reject")
	assembler:mov(edx, at(ecx, LUA_STATE_STACK))
	assembler:cmp(edx, at(ecx, LUA_STATE_TOP))
	assembler:ja("reject")
	assembler:ret()
	assembler:label("reject")
	assembler:xor(eax, eax)
	assembler:ret()
	return entry
end

---Prints the Lua state's error message when it is a string, then its stack size. The state is on the stack.
---@param context crash_live_log_context
---@param error_text number routine copying the message
---@param lua_type number
---@param lua_tolstring number
local function emit_lua_error(context, error_text, lua_type, lua_tolstring)
	local assembler, literals, write = context.assembler, context.literals, context.write
	assembler:call_cdecl(lua_type, eax, LUA_STACK_TOP)
	-- A string makes lua_tolstring return it without converting or allocating
	assembler:cmp(eax, luajit_abi.LUA_TSTRING)
	assembler:jne("size")
	write.text(literals.panic_error)
	assembler:mov(eax, at(esp))
	assembler:call_cdecl(lua_tolstring, eax, LUA_STACK_TOP, 0)
	assembler:test(eax, eax)
	assembler:je("size")
	assembler:mov(esi, eax)
	assembler:call(error_text)
	write.text(literals.newline)
	assembler:label("size")
	write.text(literals.stack_size)
	write.decimal(at_address(context.state.lua_header + LUA_STATE_STACK_SIZE))
	write.text(literals.stack_limit)
end

---Adds the exit code and, when EDI or ESI still holds the exiting lua_State (as at every exit call in the shipped
---lua51.dll), its error message and stack size. Not a fault: the thread is healthy and inside LuaJIT's panic or
---os.exit, so calling the Lua API on a state that passes the checks is safe. The stack size offset is LuaJIT 2.0's
---layout; the type byte and stack bounds are checked first so another layout prints nothing.
---@param context crash_live_log_context
---@param error_text number routine copying the error message
---@return number entry_address
function live_log_native.emit_lua_exit(context, error_text)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local saved = context.dump.context
	local check = emit_lua_state_check(context)
	local entry = assembler:begin_routine()
	write.text(literals.exit_code)
	write.decimal(at_address(context.dump.exception + minidump.EXCEPTION_PARAMETERS))
	write.text(literals.newline)
	local lua_type, lua_tolstring = context.state.lua_type, context.state.lua_tolstring
	if not (lua_type and lua_tolstring) then
		assembler:ret()
		return entry
	end
	for _, register in ipairs({ minidump.CONTEXT_EDI, minidump.CONTEXT_ESI }) do
		assembler:mov(eax, at_address(saved + register))
		assembler:call(check)
		assembler:test(eax, eax)
		assembler:jne("found")
	end
	assembler:ret()
	assembler:label("found")
	assembler:push(eax)
	emit_lua_error(context, error_text, lua_type, lua_tolstring)
	assembler:add(esp, DWORD_BYTES)
	assembler:ret()
	return entry
end

---Converts the updated entity's ID to the bits of the double a Lua call would pass, without the FPU, whose state
---belongs to the faulting thread. Leaves all bits set when no entity is being updated.
---@param context crash_live_log_context
---@param updated_entity number
---@return number entry_address
function live_log_native.emit_entity_bits(context, updated_entity)
	local assembler = context.assembler
	local entity_bits = context.state.entity_bits
	local exponent_shift = live_log_text.DOUBLE_EXPONENT_SHIFT
	local entry = assembler:begin_routine()
	assembler:mov(at_address(entity_bits), NO_ENTITY_BITS)
	assembler:mov(at_address(entity_bits + DWORD_BYTES), NO_ENTITY_BITS)
	assembler:mov(eax, at_address(updated_entity))
	assembler:test(eax, eax)
	assembler:jle("done")
	assembler:mov(ecx, live_log_text.DOUBLE_EXPONENT_BIAS + live_log_text.DWORD_BITS - 1)
	assembler:label("normalize")
	assembler:test(eax, eax)
	assembler:js("normalized") -- the leading one reached bit 31
	assembler:shl(eax, 1)
	assembler:dec(ecx)
	assembler:jmp("normalize")
	assembler:label("normalized")
	assembler:shl(eax, 1) -- drop the implicit leading one
	assembler:mov(edx, eax)
	assembler:shr(edx, live_log_text.DWORD_BITS - exponent_shift)
	assembler:shl(ecx, exponent_shift)
	assembler:or_(edx, ecx)
	assembler:shl(eax, exponent_shift)
	assembler:mov(at_address(entity_bits), eax)
	assembler:mov(at_address(entity_bits + DWORD_BYTES), edx)
	assembler:label("done")
	assembler:ret()
	return entry
end

---EAX is a stack word. Keeps it in EAX if it points into the game executable just after a call instruction,
---otherwise returns zero.
---@param context crash_live_log_context
---@param main_base number
---@param main_size integer
---@return number entry_address
function live_log_native.emit_return_check(context, main_base, main_size)
	local assembler = context.assembler
	local entry = assembler:begin_routine()
	assembler:mov(edx, eax)
	assembler:sub(edx, main_base + LONGEST_CALL_FORM)
	assembler:cmp(edx, main_size - LONGEST_CALL_FORM)
	assembler:jae("reject")
	assembler:cmp(x86.byte_at(eax, -CALL_RELATIVE_BYTES), CALL_RELATIVE)
	assembler:je("accept")
	for _, form in ipairs(CALL_FORMS) do
		assembler:mov(edx, at(eax, form.offset))
		assembler:and_(edx, form.mask)
		assembler:cmp(edx, form.value)
		assembler:je("accept")
	end
	assembler:label("reject")
	assembler:xor(eax, eax)
	assembler:label("accept")
	assembler:ret()
	return entry
end

---Prints one frame line for the return address on top of the stack, popping it. EBP counts frames.
---@param context crash_live_log_context
---@param native_location number
local function emit_frame_line(context, native_location)
	local assembler, literals, write = context.assembler, context.literals, context.write
	write.text(literals.indent)
	write.decimal(ebp)
	write.text(literals.indent)
	assembler:pop(edx)
	assembler:lea(eax, at(edx, -1))
	assembler:call(native_location)
	write.text(literals.newline)
	assembler:inc(ebp)
end

---Scans the saved stack from ESP for the first return address into the game and prints it as a frame.
---Returns when there is none.
---@param context crash_live_log_context
---@param native_location number
---@param is_return number
local function emit_first_return(context, native_location, is_return)
	local assembler, dump = context.assembler, context.dump
	assembler:mov(ecx, at_address(dump.thread + minidump.THREAD_STACK_SIZE))
	assembler:shr(ecx, DWORD_SHIFT)
	assembler:mov(esi, dump.stack)
	assembler:label("scan_return")
	assembler:test(ecx, ecx)
	assembler:jne("candidate")
	assembler:ret()
	assembler:label("candidate")
	assembler:mov(eax, at(esi))
	assembler:call(is_return)
	assembler:test(eax, eax)
	assembler:jne("first_return")
	assembler:add(esi, DWORD_BYTES)
	assembler:dec(ecx)
	assembler:jmp("scan_return")
	assembler:label("first_return")
	assembler:push(ecx)
	assembler:push(esi)
	assembler:push(eax)
	emit_frame_line(context, native_location)
	assembler:pop(esi)
	assembler:pop(ecx)
end

---Continues from ESI to the first [saved EBP][return] pair whose saved EBP points further up, at a frame that
---also ends in a return into the game. Leaves its address in EBX, or EBX zero.
---@param context crash_live_log_context
---@param is_return number
local function emit_frame_pair_search(context, is_return)
	local assembler, dump = context.assembler, context.dump
	local stack_start, stack_size = at_address(dump.thread + minidump.THREAD_STACK_START), at_address(dump.thread + minidump.THREAD_STACK_SIZE)
	assembler:label("scan_frame")
	assembler:add(esi, DWORD_BYTES)
	assembler:dec(ecx)
	assembler:cmp(ecx, FRAME_RECORD_DWORDS)
	assembler:jb("done")
	-- The saved EBP only has to point further up within a stack's size: the walk checks every frame it reads.
	assembler:mov(eax, esi)
	assembler:sub(eax, dump.stack)
	assembler:add(eax, stack_start)
	assembler:mov(edx, at(esi))
	assembler:sub(edx, eax)
	assembler:jbe("scan_frame")
	assembler:cmp(edx, MAX_FRAME_DISTANCE)
	assembler:jae("scan_frame")
	assembler:test(x86.byte_at(esi), POINTER_ALIGNMENT_MASK)
	assembler:jne("scan_frame")
	assembler:mov(eax, at(esi, DWORD_BYTES))
	assembler:call(is_return)
	assembler:test(eax, eax)
	assembler:je("scan_frame")
	-- One pair can be a coincidence. The frame it points to must also end in a return address into the game.
	assembler:mov(edx, at(esi))
	assembler:sub(edx, stack_start)
	assembler:mov(eax, stack_size)
	assembler:sub(eax, FRAME_RECORD_BYTES)
	assembler:cmp(edx, eax)
	assembler:ja("scan_frame") -- the next frame is outside the saved stack
	assembler:mov(eax, at(edx, dump.stack + DWORD_BYTES))
	assembler:call(is_return)
	assembler:test(eax, eax)
	assembler:je("scan_frame")
	assembler:mov(ebx, esi)
	assembler:sub(ebx, dump.stack)
	assembler:add(ebx, stack_start)
	assembler:label("done")
end

---When the fault's EBP is not a frame (code built without frame pointers, such as lua51.dll), prints the first
---return address into the game found above ESP as frame 1, then returns in EBX the first frame record above it
---for the frame walk to continue from. EBP counts frames.
---@param context crash_live_log_context
---@param native_location number
---@param is_return number
---@return number entry_address
function live_log_native.emit_resync(context, native_location, is_return)
	local assembler = context.assembler
	local entry = assembler:begin_routine()
	context.write.text(context.literals.resynced)
	assembler:xor(ebx, ebx)
	emit_first_return(context, native_location, is_return)
	emit_frame_pair_search(context, is_return)
	assembler:ret()
	return entry
end

---Walks only complete, aligned, ascending EBP records inside the saved stack
---@param context crash_live_log_context
---@param native_location number
---@param resync number|false
---@return number entry_address
function live_log_native.emit_stack(context, native_location, resync)
	local assembler, dump, literals = context.assembler, context.dump, context.literals
	local stack_start, stack_size = at_address(dump.thread + minidump.THREAD_STACK_START), at_address(dump.thread + minidump.THREAD_STACK_SIZE)
	local entry = assembler:begin_routine()
	context.write.text(literals.stack)
	assembler:push(ebp)
	assembler:mov(ebx, at_address(dump.context + minidump.CONTEXT_EBP))
	assembler:mov(ebp, FIRST_FRAME)
	if resync then
		assembler:mov(eax, ebx)
		assembler:sub(eax, stack_start)
		assembler:cmp(eax, stack_size)
		assembler:jb("frame") -- EBP lies in the saved stack
		assembler:call(resync)
	end
	assembler:label("frame")
	assembler:mov(eax, ebx)
	assembler:and_(eax, POINTER_ALIGNMENT_MASK)
	assembler:jne("done")
	assembler:mov(eax, ebx)
	assembler:sub(eax, stack_start)
	assembler:jb("done")
	assembler:mov(ecx, stack_size)
	assembler:sub(ecx, FRAME_RECORD_BYTES)
	assembler:jb("done")
	assembler:cmp(ecx, eax)
	assembler:jb("done")
	assembler:add(eax, dump.stack)
	assembler:mov(edx, at(eax, DWORD_BYTES))
	assembler:test(edx, edx)
	assembler:je("done")
	assembler:push(ebx)
	assembler:mov(ebx, at(eax))
	assembler:push(edx)
	emit_frame_line(context, native_location)
	assembler:pop(eax)
	assembler:cmp(ebx, eax)
	assembler:jbe("done")
	assembler:cmp(ebp, FIRST_FRAME + MAX_FRAMES)
	assembler:jb("frame")
	assembler:label("done")
	assembler:cmp(ebp, FIRST_FRAME)
	assembler:jne("return")
	context.write.text(literals.no_frames)
	assembler:label("return")
	assembler:pop(ebp)
	assembler:ret()
	return entry
end

return live_log_native
