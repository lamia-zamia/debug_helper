-- Lists objects whose first word is a known vtable, so a fault with no script behind it still names what the
-- engine was working on. Reads go through ReadProcessMemory because any of the pointers can be stale.
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module
local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module
local minidump = dofile_once("mods/debug_helper/files/scripts/crash_recorder/minidump.lua") ---@type crash_recorder_minidump_module
local live_log_text = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_text.lua") ---@type crash_live_log_text_module
local live_log_native = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_native.lua") ---@type crash_live_log_native_module

local eax, ecx, edx = x86.eax, x86.ecx, x86.edx
local esi, ebp = x86.esi, x86.ebp
local at, at_address = x86.at, x86.at_address

local DWORD_BYTES = 4
-- Scratch the object scan keeps: the value read, the pointer being checked, a count and the pointers listed
local SCRATCH_VALUE, SCRATCH_LAST, SCRATCH_COUNT, SCRATCH_LIST = 0, 4, 8, 12
-- The game compiler's std::string: a 16-byte inline buffer or a pointer, then size and capacity
local STRING_BYTES, STRING_SIZE, STRING_CAPACITY = 24, 16, 20
local STRING_INLINE_CAPACITY = 15

---@class crash_live_log_objects_module
local live_log_objects = {
	OBJECT_LIMIT = 32,
	SCRIPT_BYTES = 160, -- longest LuaComponent script path printed
}
live_log_objects.SCRATCH_BYTES = SCRATCH_LIST + live_log_objects.OBJECT_LIMIT * DWORD_BYTES

---@class crash_live_log_object_scratch
---@field value number
---@field last number
---@field count number
---@field list number

---Addresses in the scan's scratch
---@param state crash_live_log_state
---@return crash_live_log_object_scratch
local function scratch_of(state)
	local scratch = state.scratch
	return {
		value = scratch + SCRATCH_VALUE,
		last = scratch + SCRATCH_LAST,
		count = scratch + SCRATCH_COUNT,
		list = scratch + SCRATCH_LIST,
	}
end

---Reads the first word at EAX into the scratch value unless EAX was already listed, then lists EAX when that word
---is a known vtable. Ends at "fail" or "reject" with EAX zero, or returns the class name in EAX.
---@param context crash_live_log_context
---@param scratch crash_live_log_object_scratch
---@param find_range number
local function emit_read_vtable(context, scratch, find_range)
	local assembler, state = context.assembler, context.state
	assembler:mov(at_address(scratch.last), eax)
	assembler:mov(ecx, at_address(scratch.count))
	assembler:mov(edx, scratch.list)
	assembler:label("listed")
	assembler:test(ecx, ecx)
	assembler:je("read")
	assembler:cmp(eax, at(edx))
	assembler:je("reject")
	assembler:add(edx, DWORD_BYTES)
	assembler:dec(ecx)
	assembler:jmp("listed")
	assembler:label("read")
	assembler:call_stdcall(context.read_memory, win32.CURRENT_PROCESS, eax, scratch.value, DWORD_BYTES, 0)
	assembler:test(eax, eax)
	assembler:je("fail")
	assembler:mov(eax, at_address(scratch.value))
	live_log_native.emit_find(assembler, find_range, state.vtables, state.vtable_count)
	assembler:test(eax, eax)
	assembler:je("fail")
	assembler:mov(ecx, at_address(scratch.count))
	assembler:imul(ecx, ecx, DWORD_BYTES)
	assembler:add(ecx, scratch.list)
	assembler:mov(edx, at_address(scratch.last))
	assembler:mov(at(ecx), edx)
	assembler:inc(at_address(scratch.count))
	assembler:mov(eax, at(eax, live_log_native.RANGE_NAME))
	assembler:ret()
end

---EAX is a candidate pointer. Returns the class name in EAX, or zero.
---@param context crash_live_log_context
---@param scratch crash_live_log_object_scratch
---@param find_range number
---@return number entry_address
local function emit_check(context, scratch, find_range)
	local assembler, dump = context.assembler, context.dump
	local entry = assembler:begin_routine()
	live_log_native.emit_pointer_check(assembler, "reject")
	-- Pointers into the saved stack are locals, not objects
	assembler:mov(ecx, eax)
	assembler:sub(ecx, at_address(dump.thread + minidump.THREAD_STACK_START))
	assembler:cmp(ecx, at_address(dump.thread + minidump.THREAD_STACK_SIZE))
	assembler:jae("unseen")
	assembler:label("reject")
	assembler:xor(eax, eax)
	assembler:ret()
	assembler:label("unseen")
	emit_read_vtable(context, scratch, find_range)
	assembler:label("fail")
	assembler:xor(eax, eax)
	assembler:ret()
	return entry
end

---Prints the section title before the first object, then the class in EAX and its address
---@param context crash_live_log_context
---@param scratch crash_live_log_object_scratch
---@return number entry_address
local function emit_describe(context, scratch)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local entry = assembler:begin_routine()
	assembler:push(eax)
	assembler:cmp(at_address(scratch.count), 1)
	assembler:jne("row")
	write.text(literals.objects)
	assembler:label("row")
	write.text(literals.indent)
	assembler:pop(esi)
	assembler:call(context.copy)
	write.text(literals.object_at)
	write.hex(at_address(scratch.last))
	assembler:ret()
	return entry
end

---Copies the string header just read into the Lua header scratch to the script text, then prints it
---@param context crash_live_log_context
---@param text_copy number
local function emit_script_text(context, text_copy)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local header, text = context.state.lua_header, context.state.script_text
	assembler:limit_unsigned(ecx, live_log_objects.SCRIPT_BYTES, "length")
	assembler:cmp(at_address(header + STRING_CAPACITY), STRING_INLINE_CAPACITY + 1)
	assembler:jb("inline") -- a short string lives inside the object
	assembler:mov(edx, at_address(header))
	assembler:label("inline")
	assembler:push(ecx)
	assembler:call_stdcall(context.read_memory, win32.CURRENT_PROCESS, edx, text, ecx, 0)
	assembler:pop(ecx)
	assembler:test(eax, eax)
	assembler:je("done")
	assembler:mov(x86.byte_at(ecx, text), 0)
	write.text(literals.script_label)
	assembler:mov(esi, text)
	assembler:call(text_copy)
	write.text(literals.newline)
	assembler:label("done")
	assembler:ret()
end

---EAX is a LuaComponent. Prints its script_source_file. Both reads may hit freed memory, and a string that does
---not hold together (empty, capacity under the inline 15 or under its size) prints nothing.
---@param context crash_live_log_context
---@param lua_script_offset integer
---@return number entry_address
local function emit_script(context, lua_script_offset)
	local assembler = context.assembler
	local header = context.state.lua_header
	local text_copy = live_log_text.emit_source(assembler, live_log_objects.SCRIPT_BYTES + 1)
	local entry = assembler:begin_routine()
	assembler:add(eax, lua_script_offset)
	assembler:push(eax)
	assembler:call_stdcall(context.read_memory, win32.CURRENT_PROCESS, eax, header, STRING_BYTES, 0)
	assembler:pop(edx)
	assembler:test(eax, eax)
	assembler:jne("read")
	assembler:ret()
	assembler:label("read")
	assembler:mov(ecx, at_address(header + STRING_SIZE))
	assembler:mov(eax, at_address(header + STRING_CAPACITY))
	assembler:test(ecx, ecx)
	assembler:je("invalid")
	assembler:cmp(eax, STRING_INLINE_CAPACITY)
	assembler:jb("invalid")
	assembler:cmp(eax, ecx)
	assembler:jae("valid")
	assembler:label("invalid")
	assembler:ret()
	assembler:label("valid")
	emit_script_text(context, text_copy)
	return entry
end

---Adds the script line when the object just listed is a LuaComponent. A base class's vftable sits inside the
---object, so its pointer is moved back to the object's start.
---@param context crash_live_log_context
---@param scratch crash_live_log_object_scratch
---@param components crash_live_log_lua_component[]
---@param script number
---@return number entry_address
local function emit_maybe_script(context, scratch, components, script)
	local assembler = context.assembler
	local entry = assembler:begin_routine()
	for index, component in ipairs(components) do
		local next_vtable = "next_" .. index
		assembler:cmp(at_address(scratch.value), component.vtable)
		assembler:jne(next_vtable)
		assembler:mov(eax, at_address(scratch.last))
		assembler:sub(eax, component.object_offset)
		assembler:call(script)
		assembler:ret()
		assembler:label(next_vtable)
	end
	assembler:ret()
	return entry
end

---Checks the saved registers, then the saved stack from the fault outward, until the list is full
---@param context crash_live_log_context
---@param scratch crash_live_log_object_scratch
---@param check number
---@param describe number
---@param maybe_script number?
---@return number entry_address
local function emit_scan(context, scratch, check, describe, maybe_script)
	local assembler, dump, literals, write = context.assembler, context.dump, context.literals, context.write
	local entry = assembler:begin_routine()
	assembler:mov(at_address(scratch.count), 0)
	for index, register in ipairs(minidump.CONTEXT_REGISTERS) do
		local skip = "skip_" .. index
		assembler:mov(eax, at_address(dump.context + register.offset))
		assembler:call(check)
		assembler:test(eax, eax)
		assembler:je(skip)
		assembler:call(describe)
		write.text(context.state.register_notes[index])
		write.text(literals.newline)
		if maybe_script then assembler:call(maybe_script) end
		assembler:label(skip)
	end
	assembler:push(ebp)
	assembler:xor(ebp, ebp)
	assembler:label("word")
	assembler:lea(eax, at(ebp, DWORD_BYTES))
	assembler:cmp(eax, at_address(dump.thread + minidump.THREAD_STACK_SIZE))
	assembler:ja("done")
	assembler:mov(eax, at(ebp, dump.stack))
	assembler:call(check)
	assembler:test(eax, eax)
	assembler:je("next_word")
	assembler:call(describe)
	write.text(literals.stack_at)
	write.hex(ebp)
	write.character(")")
	write.text(literals.newline)
	if maybe_script then assembler:call(maybe_script) end
	assembler:cmp(at_address(scratch.count), live_log_objects.OBJECT_LIMIT)
	assembler:jae("done")
	assembler:label("next_word")
	assembler:add(ebp, DWORD_BYTES)
	assembler:jmp("word")
	assembler:label("done")
	assembler:pop(ebp)
	assembler:ret()
	return entry
end

---Emits the object section
---@param context crash_live_log_context
---@param find_range number
---@return number entry_address
function live_log_objects.emit_objects(context, find_range)
	local state = context.state
	local scratch = scratch_of(state)
	local check = emit_check(context, scratch, find_range)
	local describe = emit_describe(context, scratch)
	local maybe_script
	local components, lua_script_offset = state.lua_components, state.lua_script_offset
	if components and lua_script_offset then
		local script = emit_script(context, lua_script_offset)
		maybe_script = emit_maybe_script(context, scratch, components, script)
	end
	return emit_scan(context, scratch, check, describe, maybe_script)
end

return live_log_objects
