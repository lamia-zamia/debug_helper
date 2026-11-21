-- The vectored handler runs on the faulting thread and must survive Lua state reloads.

local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module
local minidump = dofile_once("mods/debug_helper/files/scripts/crash_recorder/minidump.lua") ---@type crash_recorder_minidump_module
local live_log = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log.lua") ---@type crash_live_log_module
local live_log_native = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_native.lua") ---@type crash_live_log_native_module
local live_log_text = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_text.lua") ---@type crash_live_log_text_module

local eax, ecx, edx, ebx = x86.eax, x86.ecx, x86.edx, x86.ebx
local esi, edi, ebp, esp = x86.esi, x86.edi, x86.ebp, x86.esp
local at, at_address = x86.at, x86.at_address

local DWORD_BYTES = 4
local DASHES = 0x2D2D2D2D -- "----", for the hex fields a fault leaves empty
local MILLISECONDS_PER_SECOND = 1000
local CONTEXT_WITHOUT_XSTATE = 0xFFFFFFBF -- the snapshot has no room for a CONTEXT_XSTATE payload
local HANDLER_ARGUMENT = 8 -- EXCEPTION_POINTERS*, above the saved ebp and the return address
local HANDLER_ARGUMENT_BYTES = 4
local POINTERS_RECORD, POINTERS_CONTEXT = 0, 4
local FILE_BEGIN = 0
local INVALID_SET_FILE_POINTER = -1
local PARAMETER_DWORDS = minidump.MAX_EXCEPTION_PARAMETERS * minidump.EXCEPTION_PARAMETER_BYTES / DWORD_BYTES
local RECORD_MARKER = "EXCEPTION"

---@class crash_recorder_observer_module
local observer = {
	RECORD_COUNT = 8,
	RECORD_MARKER = RECORD_MARKER,
	RECORD = "\r\n"
		.. RECORD_MARKER
		.. " first-chance seq=0x-------- unix=0x-------- tid=0x-------- code=0x--------"
		.. " pc=0x-------- esp=0x-------- ebp=0x-------- op=0x-------- addr=0x--------\r\n",
}

---@class crash_recorder_observer_state
---@field dump crash_recorder_dump
---@field log number
---@field dump_handle number
---@field header_bytes integer
---@field guard number
---@field sequence number
---@field written number
---@field stack_bytes number
---@field digits number
---@field text number
---@field start_tick integer
---@field start_unix integer
---@field history_snapshot number?
---@field summary crash_live_log_state
---@field exit_original number? what lua51.dll's exit import pointed to, when it gets hooked
---@field exit_record number EXCEPTION_RECORD, CONTEXT and EXCEPTION_POINTERS the exit hook fills
---@field exit_context number
---@field exit_pointers number

---@class crash_recorder_observer_context
---@field assembler x86_assembler
---@field state crash_recorder_observer_state
---@field write_file number
---@field set_file_pointer number
---@field set_end_of_file number
---@field read_memory number
---@field get_tick_count number
---@field get_error number
---@field set_error number

---@class crash_recorder_observer_routines
---@field fill_exception number
---@field log_fault number
---@field save_stack number
---@field save_code_and_dump number
---@field save_summary number

---Resolves a kernel32 export before the handler is registered
---@param name string
---@return number address
local function kernel32(name)
	return assert(win32.procedure_address("kernel32.dll", name), name .. " unavailable")
end

---Offset of the hex digits after "name=0x" in the log record
---@param name string
---@return integer
local function field_offset(name)
	local marker = name .. "=0x"
	return assert(observer.RECORD:find(marker, 1, true)) + #marker - 1
end

---Writes eight hex digits from ECX at EDI. Every caller runs after the handler's cld.
---@param assembler x86_assembler
---@param digits number
---@return number entry_address
local function emit_write_hex(assembler, digits)
	local write_hex = assembler:begin_routine()
	assembler:mov(edx, live_log_text.HEX_DIGIT_COUNT)
	live_log_text.emit_hex_digits(assembler, digits)
	assembler:ret()
	return write_hex
end

---Copies at most the stream's parameter slots, each widened to 64 bits
---@param assembler x86_assembler
---@param dump crash_recorder_dump
local function emit_copy_parameters(assembler, dump)
	assembler:mov(ecx, at(ebx, minidump.RECORD_PARAMETER_COUNT))
	assembler:limit_unsigned(ecx, minidump.MAX_EXCEPTION_PARAMETERS, "count")
	assembler:mov(at_address(dump.exception + minidump.EXCEPTION_PARAMETER_COUNT), ecx)
	assembler:test(ecx, ecx)
	assembler:je("parameters_done")
	assembler:lea(esi, at(ebx, minidump.RECORD_PARAMETERS))
	assembler:mov(edi, dump.exception + minidump.EXCEPTION_PARAMETERS)
	assembler:label("parameter")
	assembler:mov(eax, at(esi))
	assembler:mov(at(edi), eax)
	assembler:add(esi, DWORD_BYTES)
	assembler:add(edi, minidump.EXCEPTION_PARAMETER_BYTES)
	assembler:dec(ecx)
	assembler:jne("parameter")
	assembler:label("parameters_done")
end

---Copies the original x86 exception record from EBX
---@param assembler x86_assembler
---@param dump crash_recorder_dump
---@return number entry_address
local function emit_fill_exception(assembler, dump)
	local fill_exception = assembler:begin_routine()
	assembler:mov(eax, x86.fs_at(win32.TEB_THREAD_ID))
	assembler:mov(at_address(dump.thread + minidump.THREAD_ID), eax)
	assembler:mov(at_address(dump.exception + minidump.EXCEPTION_THREAD_ID), eax)
	assembler:mov(eax, x86.fs_at(win32.TEB_SELF))
	assembler:mov(at_address(dump.thread + minidump.THREAD_TEB), eax)
	assembler:mov(eax, at(ebx, minidump.RECORD_CODE))
	assembler:mov(at_address(dump.exception + minidump.EXCEPTION_CODE), eax)
	assembler:mov(eax, at(ebx, minidump.RECORD_FLAGS))
	assembler:mov(at_address(dump.exception + minidump.EXCEPTION_FLAGS), eax)
	assembler:mov(eax, at(ebx, minidump.RECORD_ADDRESS))
	assembler:mov(at_address(dump.exception + minidump.EXCEPTION_ADDRESS), eax)
	assembler:zero_dwords(dump.exception + minidump.EXCEPTION_PARAMETERS, PARAMETER_DWORDS)
	emit_copy_parameters(assembler, dump)
	assembler:ret()
	return fill_exception
end

---Writes one fixed-width hex field into the reusable log record
---@param assembler x86_assembler
---@param text_address number
---@param write_hex number
---@param name string
---@param operand x86_operand
local function emit_hex_field(assembler, text_address, write_hex, name, operand)
	assembler:mov(edi, text_address + field_offset(name))
	assembler:mov(ecx, operand)
	assembler:call(write_hex)
end

---Overwrites a log slot or the dump at a fixed file offset
---@param context crash_recorder_observer_context
---@param handle number
---@param source number
---@param size integer|x86_operand a register when the formatter just measured the text
---@param offset number|x86_operand
---@param truncate boolean?
local function emit_write_at(context, handle, source, size, offset, truncate)
	local assembler = context.assembler
	assembler:call_stdcall(context.set_file_pointer, handle, offset, 0, FILE_BEGIN)
	assembler:cmp(eax, INVALID_SET_FILE_POINTER)
	assembler:je("write_done")
	assembler:call_stdcall(context.write_file, handle, source, size, context.state.written, 0)
	if truncate then
		assembler:test(eax, eax)
		assembler:je("write_done")
		assembler:cmp(at_address(context.state.written), size)
		assembler:jne("write_done")
		assembler:call_stdcall(context.set_end_of_file, handle)
	end
	assembler:label("write_done")
end

---Writes the fault to the next slot in the log ring
---@param context crash_recorder_observer_context
---@param write_hex number
---@return number entry_address
local function emit_log_fault(context, write_hex)
	local assembler, state = context.assembler, context.state
	local dump = state.dump
	local log_fault = assembler:begin_routine()
	emit_hex_field(assembler, state.text, write_hex, "seq", at_address(state.sequence))
	emit_hex_field(assembler, state.text, write_hex, "unix", at_address(dump.time))
	emit_hex_field(assembler, state.text, write_hex, "tid", at_address(dump.thread + minidump.THREAD_ID))
	emit_hex_field(assembler, state.text, write_hex, "code", at(ebx, minidump.RECORD_CODE))
	emit_hex_field(assembler, state.text, write_hex, "pc", at(ebx, minidump.RECORD_ADDRESS))
	emit_hex_field(assembler, state.text, write_hex, "esp", at_address(dump.context + minidump.CONTEXT_ESP))
	emit_hex_field(assembler, state.text, write_hex, "ebp", at_address(dump.context + minidump.CONTEXT_EBP))
	for _, name in ipairs({ "op", "addr" }) do
		assembler:mov(at_address(state.text + field_offset(name)), DASHES)
		assembler:mov(at_address(state.text + field_offset(name) + DWORD_BYTES), DASHES)
	end
	live_log_native.emit_skip_unless_access_fault(assembler, at(ebx, minidump.RECORD_PARAMETER_COUNT), at(ebx, minidump.RECORD_CODE), "seek")
	emit_hex_field(assembler, state.text, write_hex, "op", at(ebx, minidump.RECORD_PARAMETERS))
	emit_hex_field(assembler, state.text, write_hex, "addr", at(ebx, minidump.RECORD_PARAMETERS + DWORD_BYTES))
	assembler:label("seek")
	assembler:mov(eax, at_address(state.sequence))
	assembler:dec(eax)
	assembler:and_(eax, observer.RECORD_COUNT - 1)
	assembler:imul(eax, eax, #observer.RECORD)
	assembler:add(eax, state.header_bytes)
	emit_write_at(context, state.log, state.text, #observer.RECORD, eax)
	assembler:ret()
	return log_fault
end

---Reads only the part of the stack between the saved ESP and the thread's stack base
---@param context crash_recorder_observer_context
---@return number entry_address
local function emit_save_stack(context)
	local assembler, state = context.assembler, context.state
	local dump = state.dump
	local save_stack = assembler:begin_routine()
	-- Clears the unused tail when replacing a longer snapshot
	assembler:zero_dwords(dump.stack, minidump.STACK_BYTES / DWORD_BYTES)
	assembler:mov(at_address(state.stack_bytes), 0)
	assembler:mov(esi, at_address(dump.context + minidump.CONTEXT_ESP))
	assembler:mov(eax, x86.fs_at(win32.TEB_STACK_BASE))
	assembler:cmp(esi, eax)
	assembler:jae("stack_done")
	assembler:mov(edx, x86.fs_at(win32.TEB_STACK_LIMIT))
	assembler:cmp(esi, edx)
	assembler:jb("stack_done")
	assembler:sub(eax, esi)
	assembler:limit_unsigned(eax, minidump.STACK_BYTES, "read")
	assembler:call_stdcall(context.read_memory, win32.CURRENT_PROCESS, esi, dump.stack, eax, state.stack_bytes)
	assembler:label("stack_done")
	assembler:mov(at_address(dump.thread + minidump.THREAD_STACK_START), esi)
	assembler:mov(eax, at_address(state.stack_bytes))
	assembler:mov(at_address(dump.thread + minidump.THREAD_STACK_SIZE), eax)
	assembler:mov(at_address(dump.memory), 0)
	assembler:test(eax, eax)
	assembler:je("stack_end")
	local descriptor = dump.memory + minidump.MEMORY_DESCRIPTORS
	assembler:mov(at_address(descriptor + minidump.DESCRIPTOR_START), esi)
	assembler:mov(at_address(descriptor + minidump.DESCRIPTOR_SIZE), eax)
	assembler:mov(at_address(descriptor + minidump.DESCRIPTOR_RVA), dump.stack - dump.base)
	assembler:mov(at_address(dump.memory), 1)
	assembler:label("stack_end")
	assembler:ret()
	return save_stack
end

---Adds the code bytes read at ESI as the next memory descriptor, if the read got any
---@param context crash_recorder_observer_context
local function emit_read_code(context)
	local assembler, state = context.assembler, context.state
	local dump = state.dump
	assembler:mov(at_address(state.written), 0)
	assembler:call_stdcall(context.read_memory, win32.CURRENT_PROCESS, esi, dump.code, minidump.CODE_BYTES, state.written)
	assembler:mov(eax, at_address(state.written))
	assembler:test(eax, eax)
	assembler:je("write_dump")
	assembler:mov(edi, at_address(dump.memory))
	assembler:shl(edi, minidump.MEMORY_DESCRIPTOR_SHIFT)
	assembler:add(edi, dump.memory + minidump.MEMORY_DESCRIPTORS)
	assembler:mov(at(edi, minidump.DESCRIPTOR_START), esi)
	assembler:mov(at(edi, minidump.DESCRIPTOR_SIZE), eax)
	assembler:mov(at(edi, minidump.DESCRIPTOR_RVA), dump.code - dump.base)
	assembler:inc(at_address(dump.memory))
end

---Saves code around EIP unless those bytes overlap the captured stack
---@param context crash_recorder_observer_context
---@return number entry_address
local function emit_save_code_and_dump(context)
	local assembler, state = context.assembler, context.state
	local dump = state.dump
	local save_code_and_dump = assembler:begin_routine()
	assembler:zero_dwords(dump.code, minidump.CODE_BYTES / DWORD_BYTES)
	assembler:mov(esi, at_address(dump.context + minidump.CONTEXT_EIP))
	assembler:and_(esi, -minidump.CODE_BYTES)
	assembler:mov(edx, at_address(state.stack_bytes))
	assembler:test(edx, edx)
	assembler:je("read_code")
	assembler:mov(ecx, at_address(dump.thread + minidump.THREAD_STACK_START))
	assembler:add(edx, ecx)
	assembler:cmp(esi, edx)
	assembler:jae("read_code")
	assembler:lea(edx, at(esi, minidump.CODE_BYTES))
	assembler:cmp(ecx, edx)
	assembler:jb("write_dump") -- overlapping the captured stack range
	assembler:label("read_code")
	emit_read_code(context)
	assembler:label("write_dump")
	assembler:mov(eax, at_address(dump.memory))
	assembler:shl(eax, minidump.MEMORY_DESCRIPTOR_SHIFT)
	assembler:add(eax, minidump.MEMORY_DESCRIPTORS)
	assembler:mov(at_address(dump.memory_size), eax)
	emit_write_at(context, state.dump_handle, dump.base, dump.size, 0)
	assembler:ret()
	return save_code_and_dump
end

---Formats the report, then writes it after the raw records
---@param context crash_recorder_observer_context
---@param write_hex number
---@return number entry_address
local function emit_save_summary(context, write_hex)
	local assembler, state = context.assembler, context.state
	local format_summary = live_log.generate(assembler, state.dump, state.summary, write_hex, context.read_memory)
	local save_summary = assembler:begin_routine()
	assembler:call(format_summary)
	assembler:mov(ebx, eax)
	local summary_offset = state.header_bytes + observer.RECORD_COUNT * #observer.RECORD
	emit_write_at(context, state.log, state.summary.output, ebx, summary_offset, true)
	assembler:ret()
	return save_summary
end

---Lets Windows continue dispatching the exception
---@param assembler x86_assembler
local function emit_continue_search(assembler)
	assembler:xor(eax, eax)
	assembler:pop(edi)
	assembler:pop(esi)
	assembler:pop(ebx)
	assembler:leave()
	assembler:ret(HANDLER_ARGUMENT_BYTES)
end

---Sets the dump's time from the tick count, without calling into the CRT
---@param context crash_recorder_observer_context
local function emit_fault_time(context)
	local assembler, state = context.assembler, context.state
	assembler:call(context.get_tick_count)
	assembler:sub(eax, state.start_tick)
	assembler:xor(edx, edx)
	assembler:mov(ecx, MILLISECONDS_PER_SECOND)
	assembler:div(ecx)
	assembler:add(eax, state.start_unix)
	assembler:mov(at_address(state.dump.time), eax)
end

---Saves everything about the fault in EBX, with its name literal on the stack, then writes the files
---@param context crash_recorder_observer_context
---@param routines crash_recorder_observer_routines
local function emit_capture(context, routines)
	local assembler, state = context.assembler, context.state
	local dump = state.dump
	assembler:inc(at_address(state.sequence))
	emit_fault_time(context)
	assembler:mov(eax, at(ebp, HANDLER_ARGUMENT))
	assembler:mov(esi, at(eax, POINTERS_CONTEXT))
	assembler:mov(edi, dump.context)
	assembler:mov(ecx, minidump.CONTEXT_BYTES / DWORD_BYTES)
	assembler:cld()
	assembler:rep_movsd()
	assembler:and_(at_address(dump.context + minidump.CONTEXT_FLAGS), CONTEXT_WITHOUT_XSTATE)
	assembler:call(routines.fill_exception)
	if state.history_snapshot then assembler:call_cdecl(state.history_snapshot, dump.history) end
	assembler:call(routines.log_fault)
	assembler:call(routines.save_stack)
	assembler:pop(esi)
	assembler:push(ebx)
	assembler:mov(ebx, esi)
	assembler:call(routines.save_summary)
	assembler:pop(ebx)
	assembler:call(routines.save_code_and_dump)
end

---Filters exceptions and serializes writes while preserving the thread's last error
---@param context crash_recorder_observer_context
---@param routines crash_recorder_observer_routines
---@return number entry_address
local function emit_entry(context, routines)
	local assembler, state = context.assembler, context.state
	local entry = assembler:begin_routine()
	assembler:push(ebp)
	assembler:mov(ebp, esp)
	assembler:push(ebx)
	assembler:push(esi)
	assembler:push(edi)
	assembler:mov(eax, at(ebp, HANDLER_ARGUMENT))
	assembler:mov(ebx, at(eax, POINTERS_RECORD))
	for status, name in pairs(state.summary.exceptions) do
		assembler:mov(esi, name)
		assembler:cmp(at(ebx, minidump.RECORD_CODE), status)
		assembler:je("observe")
	end
	assembler:label("continue")
	emit_continue_search(assembler)
	assembler:label("observe")
	assembler:try_lock(at_address(state.guard))
	assembler:jne("continue")
	assembler:call(context.get_error)
	assembler:push(eax)
	assembler:push(esi)
	emit_capture(context, routines)
	assembler:mov(at_address(state.guard), 0)
	assembler:call(context.set_error)
	emit_continue_search(assembler)
	return entry
end

---LuaJIT ends the process with exit() after its panic (an error outside any pcall) and in os.exit, which no
---exception handler sees. This takes lua51.dll's exit import: it turns the registers at the call into a context,
---hands the handler a record with the exit status as its parameter, then lets exit run. Two threads exiting at
---once would share the buffers; the handler's guard keeps the files consistent.
---@param assembler x86_assembler
---@param state crash_recorder_observer_state
---@param handler number the vectored handler's entry
---@param exit_original number
---@return number entry_address
local function emit_exit_hook(assembler, state, handler, exit_original)
	local record, context = state.exit_record, state.exit_context
	local entry = assembler:begin_routine()
	for _, register in ipairs(minidump.CONTEXT_REGISTERS) do
		if register.offset ~= minidump.CONTEXT_ESP then assembler:mov(at_address(context + register.offset), register.operand) end
	end
	assembler:mov(eax, at(esp))
	assembler:mov(at_address(context + minidump.CONTEXT_EIP), eax) -- the instruction after the call
	assembler:mov(at_address(record + minidump.RECORD_ADDRESS), eax)
	assembler:lea(eax, at(esp, DWORD_BYTES))
	assembler:mov(at_address(context + minidump.CONTEXT_ESP), eax) -- ESP as the caller sees it after the call
	assembler:mov(eax, at(esp, DWORD_BYTES))
	assembler:mov(at_address(record + minidump.RECORD_PARAMETERS), eax) -- the exit status
	assembler:call_stdcall(handler, state.exit_pointers)
	assembler:mov(eax, exit_original)
	assembler:jmp(eax)
	return entry
end

---Generates the handler and resolves everything it needs before a fault
---@param code_base number
---@param state crash_recorder_observer_state
---@return number entry_address
---@return string machine_code
---@return number? exit_hook entry for lua51.dll's exit import, when state.exit_original is set
function observer.generate(code_base, state)
	local assembler = x86.new_assembler(code_base)
	local context = {
		assembler = assembler,
		state = state,
		write_file = kernel32("WriteFile"),
		set_file_pointer = kernel32("SetFilePointer"),
		set_end_of_file = kernel32("SetEndOfFile"),
		read_memory = kernel32("ReadProcessMemory"),
		get_tick_count = kernel32("GetTickCount"),
		get_error = kernel32("GetLastError"),
		set_error = kernel32("SetLastError"),
	}
	-- Emission order fixes each routine's address, so each is emitted on its own line
	local write_hex = emit_write_hex(assembler, state.digits)
	local fill_exception = emit_fill_exception(assembler, state.dump)
	local log_fault = emit_log_fault(context, write_hex)
	local save_stack = emit_save_stack(context)
	local save_code_and_dump = emit_save_code_and_dump(context)
	local save_summary = emit_save_summary(context, write_hex)
	local entry = emit_entry(context, {
		fill_exception = fill_exception,
		log_fault = log_fault,
		save_stack = save_stack,
		save_code_and_dump = save_code_and_dump,
		save_summary = save_summary,
	})
	local exit_hook = state.exit_original and emit_exit_hook(assembler, state, entry, state.exit_original)
	return entry, assembler:finish(), exit_hook
end

return observer
