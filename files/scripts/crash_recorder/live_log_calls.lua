-- The Lua half of the report: the call still in progress on the fault thread, the removals and changes rings, and
-- the recent calls, formatted from the history snapshot the handler saved into the dump.
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module
local minidump = dofile_once("mods/debug_helper/files/scripts/crash_recorder/minidump.lua") ---@type crash_recorder_minidump_module
local history_layout = dofile_once("mods/debug_helper/files/scripts/crash_recorder/history_layout.lua") ---@type crash_recorder_history_layout_module
local live_log_text = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_text.lua") ---@type crash_live_log_text_module

local eax, ecx, edx, ebx = x86.eax, x86.ecx, x86.edx, x86.ebx
local esi, esp = x86.esi, x86.esp
local at, at_address = x86.at, x86.at_address

local DWORD_BYTES, DWORD_SHIFT = 4, 2
local BOTH_NUMERIC = history_layout.FIRST_NUMERIC + history_layout.SECOND_NUMERIC
local WRAPPER_FUNCTION = 8 -- LuaJIT's wrapper call: the return address, the Lua state, then the C function
local WRAPPER_ARGUMENT_DWORDS = 2

---@class crash_live_log_calls_module
local live_log_calls = {
	NAME_ENTRY_BYTES = 8, -- a binding's address, then a pointer to its name
	NAME_ENTRY_TEXT = 4,
}

---@class crash_live_log_call_routines
---@field number number
---@field api_name number
---@field source number
---@field text number? the key rings' string argument

---@class crash_live_log_call_sections
---@field history number
---@field key_histories number[]
---@field active number?

---Searches the address-to-name table for EAX, from the entry register on, counting down the count register
---@param assembler x86_assembler
---@param history crash_live_log_history
---@param entry x86_operand
---@param count x86_operand
---@param found string
---@param missing string
local function emit_name_search(assembler, history, entry, count, found, missing)
	assembler:mov(entry, history.name_table)
	assembler:mov(count, history.name_count)
	assembler:label("name")
	assembler:test(count, count)
	assembler:je(missing)
	assembler:cmp(eax, at(entry))
	assembler:je(found)
	assembler:add(entry, live_log_calls.NAME_ENTRY_BYTES)
	assembler:dec(count)
	assembler:jmp("name")
end

---Points the register at slot (register mod capacity) of a ring of entries
---@param assembler x86_assembler
---@param register x86_operand
---@param capacity integer
---@param entry_bytes integer
---@param base number|x86_operand
local function emit_ring_slot(assembler, register, capacity, entry_bytes, base)
	assembler:and_(register, capacity - 1)
	assembler:imul(register, register, entry_bytes)
	assembler:add(register, base)
end

---Looks up a recorded pointer in the startup dictionary
---@param context crash_live_log_context
---@param history crash_live_log_history
---@return number entry_address
local function emit_api_name(context, history)
	local assembler = context.assembler
	local entry = assembler:begin_routine()
	assembler:mov(eax, at(ebx, history_layout.ENTRY_TARGET))
	emit_name_search(assembler, history, esi, ecx, "known", "unknown")
	assembler:label("known")
	assembler:mov(esi, at(esi, live_log_calls.NAME_ENTRY_TEXT))
	assembler:call(context.copy)
	assembler:ret()
	assembler:label("unknown")
	context.write.hex(at(ebx, history_layout.ENTRY_TARGET))
	assembler:ret()
	return entry
end

---Prints how long before the snapshot the call was made
---@param context crash_live_log_context
local function emit_call_time(context)
	local assembler = context.assembler
	assembler:mov(eax, at_address(context.dump.history + history_layout.SNAPSHOT_TICK))
	assembler:sub(eax, at(ebx, history_layout.ENTRY_TICK))
	assembler:je("elapsed")
	context.write.character("-")
	assembler:label("elapsed")
	assembler:call(context.decimal)
	context.write.text(context.literals.milliseconds)
end

---Prints the numeric arguments the hook could read
---@param context crash_live_log_context
---@param number number
local function emit_call_arguments(context, number)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local numeric = x86.byte_at(ebx, history_layout.ENTRY_NUMERIC)
	assembler:test(numeric, history_layout.FIRST_NUMERIC)
	assembler:je("no_first")
	write.text(literals.first_argument)
	assembler:lea(esi, at(ebx, history_layout.ENTRY_ARGUMENTS))
	assembler:call(number)
	assembler:label("no_first")
	assembler:test(numeric, history_layout.SECOND_NUMERIC)
	assembler:je("no_second")
	assembler:test(numeric, history_layout.FIRST_NUMERIC)
	assembler:je("second_only")
	write.text(literals.next_argument)
	assembler:jmp("second_value")
	assembler:label("second_only")
	write.text(literals.second_argument)
	assembler:label("second_value")
	assembler:lea(esi, at(ebx, history_layout.ENTRY_ARGUMENTS + history_layout.ARGUMENT_BYTES))
	assembler:call(number)
	assembler:label("no_second")
end

---Prints a key call's string argument, quoted
---@param context crash_live_log_context
---@param text number
local function emit_call_text(context, text)
	local assembler, write = context.assembler, context.write
	assembler:cmp(x86.byte_at(ebx, history_layout.KEY_TEXT), 0)
	assembler:je("no_text")
	assembler:test(x86.byte_at(ebx, history_layout.ENTRY_NUMERIC), BOTH_NUMERIC)
	assembler:je("quote")
	write.text(context.literals.comma)
	assembler:label("quote")
	write.character('"')
	assembler:lea(esi, at(ebx, history_layout.KEY_TEXT))
	assembler:call(text)
	write.character('"')
	assembler:label("no_text")
end

---Prints the Lua file and line that made the call
---@param context crash_live_log_context
---@param source number
local function emit_call_location(context, source)
	local assembler, literals, write = context.assembler, context.literals, context.write
	write.text(literals.location)
	assembler:cmp(x86.byte_at(ebx, history_layout.ENTRY_SOURCE), 0)
	assembler:je("no_source")
	assembler:lea(esi, at(ebx, history_layout.ENTRY_SOURCE))
	assembler:call(source)
	write.character(":")
	assembler:cmp(at(ebx, history_layout.ENTRY_LINE), 0)
	assembler:jle("no_line")
	write.decimal(at(ebx, history_layout.ENTRY_LINE))
	assembler:jmp("thread")
	assembler:label("no_line")
	write.character("?")
	assembler:jmp("thread")
	assembler:label("no_source")
	write.text(literals.unknown_source)
	assembler:label("thread")
end

---Tags the call with its thread, and marks the fault thread
---@param context crash_live_log_context
local function emit_call_thread(context)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local thread = at(ebx, history_layout.ENTRY_THREAD)
	assembler:cmp(thread, context.state.main_thread)
	assembler:jne("other_thread")
	write.text(literals.main_thread_tag)
	assembler:jmp("tagged")
	assembler:label("other_thread")
	write.text(literals.thread)
	write.decimal(thread)
	write.character("]")
	assembler:label("tagged")
	assembler:mov(eax, thread)
	assembler:cmp(eax, at_address(context.dump.thread + minidump.THREAD_ID))
	assembler:jne("line_end")
	write.text(literals.fault_thread)
	assembler:label("line_end")
end

---Prints how many identical calls the key entry collapsed
---@param context crash_live_log_context
local function emit_call_repeats(context)
	local assembler, write = context.assembler, context.write
	local repeats = at(ebx, history_layout.KEY_REPEATS)
	assembler:cmp(repeats, 1)
	assembler:jbe("no_repeats")
	write.text(context.literals.repeats)
	write.decimal(repeats)
	write.character(")")
	assembler:label("no_repeats")
end

---Marks a call whose first argument is the entity being updated. Bit equality with the converted ID works because
---the saved argument is the exact double Lua passed.
---@param context crash_live_log_context
local function emit_same_entity(context)
	local assembler = context.assembler
	local entity_bits = context.state.entity_bits
	assembler:test(x86.byte_at(ebx, history_layout.ENTRY_NUMERIC), history_layout.FIRST_NUMERIC)
	assembler:je("other_entity")
	assembler:mov(eax, at(ebx, history_layout.ENTRY_ARGUMENTS))
	assembler:cmp(eax, at_address(entity_bits))
	assembler:jne("other_entity")
	assembler:mov(eax, at(ebx, history_layout.ENTRY_ARGUMENTS + DWORD_BYTES))
	assembler:cmp(eax, at_address(entity_bits + DWORD_BYTES))
	assembler:jne("other_entity")
	context.write.text(context.literals.same_entity)
	assembler:label("other_entity")
end

---Formats one call into the preallocated buffer. EBX points to its saved entry. A key call also carries a repeat
---count and a string argument.
---@param context crash_live_log_context
---@param routines crash_live_log_call_routines
---@return number entry_address
local function emit_call(context, routines)
	local assembler = context.assembler
	local entry = assembler:begin_routine()
	emit_call_time(context)
	assembler:call(routines.api_name)
	context.write.character("(")
	emit_call_arguments(context, routines.number)
	if routines.text then emit_call_text(context, routines.text) end
	emit_call_location(context, routines.source)
	emit_call_thread(context)
	if routines.text then emit_call_repeats(context) end
	if context.state.updated_entity then emit_same_entity(context) end
	context.write.text(context.literals.newline)
	assembler:ret()
	return entry
end

---Returns from the routine unless the snapshot was taken while the hook was recording
---@param assembler x86_assembler
---@param dump crash_recorder_dump
---@param before_return fun()? what to print first
local function emit_return_unless_recording(assembler, dump, before_return)
	assembler:cmp(at_address(dump.history + history_layout.SNAPSHOT_STATUS), history_layout.STATUS_RECORDING)
	assembler:je("available")
	if before_return then before_return() end
	assembler:ret()
	assembler:label("available")
end

---Walks the snapshot oldest first, including when the ring has wrapped
---@param context crash_live_log_context
---@param format_call number
---@return number entry_address
local function emit_history(context, format_call)
	local assembler, dump, literals, write = context.assembler, context.dump, context.literals, context.write
	local entry = assembler:begin_routine()
	emit_return_unless_recording(assembler, dump, function()
		write.text(literals.no_history)
	end)
	write.text(literals.history)
	assembler:mov(ebx, at_address(dump.history + history_layout.SNAPSHOT_SEQUENCE))
	assembler:test(ebx, ebx)
	assembler:jne("nonempty")
	write.text(literals.no_calls)
	assembler:ret()
	assembler:label("nonempty")
	assembler:mov(eax, ebx)
	assembler:limit_unsigned(eax, history_layout.CAPACITY, "count")
	assembler:push(eax)
	assembler:sub(ebx, eax)
	assembler:label("next_call")
	assembler:push(ebx)
	emit_ring_slot(assembler, ebx, history_layout.CAPACITY, history_layout.ENTRY_BYTES, dump.history + history_layout.SNAPSHOT_ENTRIES)
	assembler:call(format_call)
	assembler:pop(ebx)
	assembler:inc(ebx)
	assembler:sub(at(esp), 1)
	assembler:jne("next_call")
	assembler:add(esp, DWORD_BYTES)
	assembler:ret()
	return entry
end

---Adds the Lua frames above a key call. EBX points to its saved entry.
---@param context crash_live_log_context
---@param source number
---@return number entry_address
local function emit_callers(context, source)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local entry = assembler:begin_routine()
	assembler:lea(eax, at(ebx, history_layout.KEY_CALLER_FRAMES))
	assembler:mov(ecx, history_layout.KEY_CALLERS)
	assembler:label("caller")
	assembler:cmp(x86.byte_at(eax, history_layout.FRAME_SOURCE), 0)
	assembler:je("done")
	assembler:push(ecx)
	assembler:push(eax)
	write.text(literals.caller)
	assembler:mov(esi, at(esp))
	assembler:add(esi, history_layout.FRAME_SOURCE)
	assembler:call(source)
	write.character(":")
	assembler:mov(eax, at(esp))
	write.decimal(at(eax, history_layout.FRAME_LINE))
	write.text(literals.newline)
	assembler:pop(eax)
	assembler:pop(ecx)
	assembler:add(eax, history_layout.FRAME_BYTES)
	assembler:dec(ecx)
	assembler:jne("caller")
	assembler:label("done")
	assembler:ret()
	return entry
end

---Lists one key ring newest first, so the calls nearest the fault lead the section
---@param context crash_live_log_context
---@param format_call number
---@param format_callers number
---@param tier integer
---@param title number
---@return number entry_address
local function emit_key_history(context, format_call, format_callers, tier, title)
	local assembler, dump, write = context.assembler, context.dump, context.write
	local ring = dump.history + history_layout.SNAPSHOT_KEY_ENTRIES + tier * history_layout.KEY_CAPACITY * history_layout.KEY_ENTRY_BYTES
	local entry = assembler:begin_routine()
	emit_return_unless_recording(assembler, dump)
	write.text(title)
	assembler:mov(ebx, at_address(dump.history + history_layout.SNAPSHOT_KEY_SEQUENCES + tier * DWORD_BYTES))
	assembler:test(ebx, ebx)
	assembler:jne("nonempty")
	write.text(context.literals.no_key_calls)
	assembler:ret()
	assembler:label("nonempty")
	assembler:mov(eax, ebx)
	assembler:limit_unsigned(eax, history_layout.KEY_CAPACITY, "count")
	assembler:push(eax)
	assembler:label("next_call")
	assembler:dec(ebx)
	assembler:push(ebx)
	emit_ring_slot(assembler, ebx, history_layout.KEY_CAPACITY, history_layout.KEY_ENTRY_BYTES, ring)
	assembler:call(format_call)
	assembler:call(format_callers)
	assembler:pop(ebx)
	assembler:sub(at(esp), 1)
	assembler:jne("next_call")
	assembler:add(esp, DWORD_BYTES)
	assembler:ret()
	return entry
end

---Scans the saved stack for a return address into lua51.dll followed by the Lua state and a known binding: LuaJIT's
---pending call to the C-function wrapper. Ends at "found" with the binding in EAX and its name entry in EDX.
---@param context crash_live_log_context
---@param history crash_live_log_history
---@param lua_base number
---@param lua_size integer
local function emit_find_pending_binding(context, history, lua_base, lua_size)
	local assembler, dump = context.assembler, context.dump
	assembler:cmp(at_address(dump.history + history_layout.SNAPSHOT_STATUS), history_layout.STATUS_RECORDING)
	assembler:jne("none")
	assembler:mov(ecx, at_address(dump.thread + minidump.THREAD_STACK_SIZE))
	assembler:shr(ecx, DWORD_SHIFT)
	assembler:sub(ecx, WRAPPER_ARGUMENT_DWORDS)
	assembler:ja("start")
	assembler:label("none")
	assembler:ret()
	assembler:label("start")
	assembler:mov(esi, dump.stack)
	assembler:label("word")
	assembler:mov(eax, at(esi))
	assembler:sub(eax, lua_base)
	assembler:cmp(eax, lua_size)
	assembler:jae("next_word")
	assembler:mov(eax, at(esi, WRAPPER_FUNCTION))
	emit_name_search(assembler, history, edx, ebx, "found", "next_word")
	assembler:label("next_word")
	assembler:add(esi, DWORD_BYTES)
	assembler:dec(ecx)
	assembler:jne("word")
	assembler:ret()
end

---Finds the newest record of the binding in EAX made on the fault thread, and prints it
---@param context crash_live_log_context
---@param format_call number
local function emit_newest_record(context, format_call)
	local assembler, dump = context.assembler, context.dump
	assembler:mov(ebx, at_address(dump.history + history_layout.SNAPSHOT_SEQUENCE))
	assembler:mov(ecx, ebx)
	assembler:limit_unsigned(ecx, history_layout.CAPACITY, "count")
	assembler:test(ecx, ecx)
	assembler:je("unrecorded")
	assembler:label("entry")
	assembler:dec(ebx)
	assembler:mov(edx, ebx)
	emit_ring_slot(assembler, edx, history_layout.CAPACITY, history_layout.ENTRY_BYTES, dump.history + history_layout.SNAPSHOT_ENTRIES)
	assembler:cmp(eax, at(edx, history_layout.ENTRY_TARGET))
	assembler:jne("next_entry")
	assembler:mov(esi, at(edx, history_layout.ENTRY_THREAD))
	assembler:cmp(esi, at_address(dump.thread + minidump.THREAD_ID))
	assembler:je("row")
	assembler:label("next_entry")
	assembler:dec(ecx)
	assembler:jne("entry")
	assembler:label("unrecorded")
	assembler:ret()
	assembler:label("row")
	assembler:mov(ebx, edx)
	assembler:call(format_call)
	assembler:ret()
end

---Prints the binding the fault thread was still inside, and its newest record
---@param context crash_live_log_context
---@param history crash_live_log_history
---@param lua_base number
---@param lua_size integer
---@param format_call number
---@return number entry_address
local function emit_active_call(context, history, lua_base, lua_size, format_call)
	local assembler, literals, write = context.assembler, context.literals, context.write
	local entry = assembler:begin_routine()
	emit_find_pending_binding(context, history, lua_base, lua_size)
	assembler:label("found")
	assembler:push(eax)
	assembler:push(edx)
	write.text(literals.active)
	assembler:pop(edx)
	assembler:mov(esi, at(edx, live_log_calls.NAME_ENTRY_TEXT))
	assembler:call(context.copy)
	write.text(literals.newline)
	assembler:pop(eax)
	emit_newest_record(context, format_call)
	return entry
end

---Emits every Lua section, in the order the routines are laid out
---@param context crash_live_log_context
---@param history crash_live_log_history
---@return crash_live_log_call_sections
function live_log_calls.emit(context, history)
	local assembler, literals = context.assembler, context.literals
	local number = live_log_text.emit_number(context)
	local api_name = emit_api_name(context, history)
	local source = live_log_text.emit_source(assembler, history_layout.SOURCE_BYTES)
	local format_call = emit_call(context, { number = number, api_name = api_name, source = source })
	local format_history = emit_history(context, format_call)
	local key_text = live_log_text.emit_source(assembler, history_layout.KEY_TEXT_BYTES)
	local format_key_call = emit_call(context, { number = number, api_name = api_name, source = source, text = key_text })
	local format_callers = emit_callers(context, source)
	local removals = emit_key_history(context, format_key_call, format_callers, 0, literals.removals)
	local changes = emit_key_history(context, format_key_call, format_callers, 1, literals.changes)
	local lua_base, lua_size = history.lua_base, history.lua_size
	local active = lua_base and lua_size and emit_active_call(context, history, lua_base, lua_size, format_call) or nil
	return { history = format_history, key_histories = { removals, changes }, active = active }
end

return live_log_calls
