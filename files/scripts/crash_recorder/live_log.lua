-- Formats the saved snapshot directly in the native handler, without Lua or CRT calls. At install this lays out
-- the literals and lookup tables the handler reads; the live_log_* files emit the code for each section.
local ffi = require("ffi")
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module
local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module
local minidump = dofile_once("mods/debug_helper/files/scripts/crash_recorder/minidump.lua") ---@type crash_recorder_minidump_module
local symbols = dofile_once("mods/debug_helper/files/scripts/crash_recorder/symbols.lua") ---@type crash_recorder_symbols_module
local history_layout = dofile_once("mods/debug_helper/files/scripts/crash_recorder/history_layout.lua") ---@type crash_recorder_history_layout_module
local live_log_text = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_text.lua") ---@type crash_live_log_text_module
local live_log_native = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_native.lua") ---@type crash_live_log_native_module
local live_log_objects = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_objects.lua") ---@type crash_live_log_objects_module
local live_log_calls = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_calls.lua") ---@type crash_live_log_calls_module
local live_log_lua_stack = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log_lua_stack.lua") ---@type crash_live_log_lua_stack_module

local eax, ebx, esi, edi = x86.eax, x86.ebx, x86.esi, x86.edi

local TEXT_BYTES = 8192
local SUMMARY_BYTES = 24 * 1024 + live_log_lua_stack.TEXT_BYTES -- Fault, Lua stack, 24 named frames, objects.
local ROW_BYTES = 384 -- Includes room for 128 bytes of API name and a 91-byte source path.
local KEY_ROW_BYTES = ROW_BYTES + 480 -- Adds the quoted string argument, a repeat count and three caller lines.
local DWORD_BYTES = 4
local ENTITY_BITS_BYTES = 8 -- the updated entity's ID as the double a Lua argument would hold
local SCRIPT_TEXT_BYTES = live_log_objects.SCRIPT_BYTES + DWORD_BYTES -- the path, its NUL and alignment
local LUA_ERROR_BYTES = 200 -- longest LuaJIT panic message printed
local MAX_LUA_COMPONENT_VTABLES = 4
local RANGE_DWORDS = live_log_native.RANGE_BYTES / DWORD_BYTES
local NAME_ENTRY_DWORDS = live_log_calls.NAME_ENTRY_BYTES / DWORD_BYTES
local LITERALS = {
	title = "\r\nLatest recorded native fault\r\n",
	code = " (0x",
	address = ") at ",
	separator = " | ",
	stack = "\r\nSaved frame-pointer chain (optimized frames may be absent)\r\n",
	no_frames = "No caller frames available.\r\n",
	indent = "  ",
	read = "Attempted read at ",
	write = "Attempted write at ",
	execute = "Attempted execute at ",
	access = "Attempted memory access at ",
	near_null = " (near null)",
	newline = "\r\n",
	hex = "0x",
	floating = "<in dump>",
	no_history = "\r\nLua history is unavailable.\r\n",
	history_off = "\r\nLua history is off in Debug Helper's mod settings, so no Lua calls were recorded.\r\n",
	registers = "Registers ",
	objects = "\r\nEngine objects the fault thread was holding (registers, then stack from the fault outward)\r\n",
	object_at = " at ",
	stack_at = "  (stack +",
	active = "\r\nLua call in progress on the fault thread (it had not returned)  ",
	removals = "\r\nRemovals requested by Lua, newest first (start here, * marks the fault thread)\r\n",
	changes = "\r\nCreations and changes requested by Lua, newest first\r\n",
	repeats = "  (x",
	caller = "      called from ",
	no_key_calls = "None recorded.\r\n",
	comma = ", ",
	history = "\r\nRecent Lua engine calls (oldest first, * marks the fault thread)\r\n",
	no_calls = "No Lua engine calls captured.\r\n",
	milliseconds = " ms  ",
	first_argument = "arg1=",
	next_argument = ", arg2=",
	second_argument = "arg2=",
	location = ")  ",
	unknown_source = "Lua file unavailable",
	thread = "  [thread ",
	main_thread_tag = "  [main thread]",
	fault_thread = " *",
	fault_on_main = "Fault thread: main\r\n",
	fault_on_thread = "Fault thread: ",
	not_main = " (not the main thread)\r\n",
	entity = "Entity being updated (GetUpdatedEntityID): ",
	no_entity = "none",
	same_entity = "  <- same id as the entity being updated",
	outside_module = " (outside the startup modules: JIT-compiled Lua or a DLL loaded later)",
	nearest_export = "nearest export ",
	script_label = "      script ",
	exit_code = "Exit code ",
	panic_error = "Unprotected Lua error (LuaJIT panic): ",
	stack_size = "That Lua state's stack size: ",
	stack_limit = " slots (LuaJIT's limit is 65,500)\r\n",
	resynced = "  (no usable frame pointer at the fault: frames start at the first return address into the game on the stack)\r\n",
	hex_digits = "0123456789abcdef",
}

---@class crash_live_log_literals
---@field title number
---@field code number
---@field address number
---@field separator number
---@field stack number
---@field no_frames number
---@field indent number
---@field read number
---@field write number
---@field execute number
---@field access number
---@field near_null number
---@field newline number
---@field hex number
---@field floating number
---@field no_history number
---@field history_off number
---@field registers number
---@field objects number
---@field object_at number
---@field stack_at number
---@field active number
---@field removals number
---@field changes number
---@field repeats number
---@field caller number
---@field no_key_calls number
---@field comma number
---@field history number
---@field no_calls number
---@field milliseconds number
---@field first_argument number
---@field next_argument number
---@field second_argument number
---@field location number
---@field unknown_source number
---@field thread number
---@field main_thread_tag number
---@field fault_thread number
---@field fault_on_main number
---@field fault_on_thread number
---@field not_main number
---@field entity number
---@field no_entity number
---@field same_entity number
---@field outside_module number
---@field nearest_export number
---@field script_label number
---@field exit_code number
---@field panic_error number
---@field stack_size number
---@field stack_limit number
---@field resynced number
---@field hex_digits number
---@field lua_stack_title number
---@field lua_slots_used number
---@field lua_gettop number
---@field lua_stack_slots number
---@field lua_top_slots number
---@field lua_window number
---@field lua_window_end number
---@field lua_count number
---@field lua_more_strings number
---@field lua_no_strings number
---@field lua_unreadable number
---@field lua_bad_string number
---@field lua_truncated number
---@field lua_bytes number
---@field lua_number number
---@field lua_unknown_tag number
---@field lua_unwound number
---@field lua_no_state number

---@class crash_live_log_history
---@field name_table number
---@field name_count integer
---@field lua_base number? lua51.dll, where LuaJIT's pending C call returns to
---@field lua_size integer?

---@class crash_live_log_lua_component
---@field vtable number
---@field object_offset integer

---@class crash_live_log_scratch
---@field scratch number the object scan's
---@field entity_bits number
---@field regions number the named-region table
---@field lua_header number the first bytes of a lua_State or std::string, read without trusting the pointer
---@field script_text number
---@field lua_stack number the Lua stack section's

---@class crash_live_log_state
---@field output number where the report text goes
---@field exceptions table<integer, number> recorded exception codes to their name literals
---@field literals crash_live_log_literals
---@field register_names number[]
---@field register_notes number[]
---@field scratch number
---@field entity_bits number
---@field regions number
---@field lua_header number
---@field script_text number
---@field lua_stack number
---@field main_thread integer
---@field updated_entity number?
---@field lua_type number?
---@field lua_tolstring number?
---@field lua_base number? where lua51.dll lies, for the Lua stack section
---@field lua_size integer?
---@field history crash_live_log_history?
---@field main_base number?
---@field main_size integer?
---@field modules number
---@field module_count integer
---@field symbols number
---@field symbol_count integer
---@field vtables number
---@field vtable_count integer
---@field exports number
---@field export_count integer
---@field lua_script_offset integer?
---@field lua_components crash_live_log_lua_component[]?

---@class crash_live_log_pool
---@field buffer ffi.cdata*
---@field offset integer

---@class crash_live_log_table_cursor
---@field position ffi.cdata*

---@class crash_live_log_module
local live_log = {
	EXCEPTIONS = {
		[minidump.LUA_EXIT] = "LuaJIT closed the game",
		[minidump.ACCESS_VIOLATION] = "Access violation",
		[minidump.IN_PAGE_ERROR] = "In-page error",
		[0xC000001D] = "Illegal instruction",
		[0xC0000094] = "Integer divide by zero",
		[0xC0000095] = "Integer overflow",
		[0xC0000096] = "Privileged instruction",
		[0xC00000FD] = "Stack overflow",
		[0xC0000374] = "Heap corruption",
		[0xC0000409] = "Fail-fast or stack buffer overrun",
	},
}

---Bytes of formatted call rows, which follow the summary in the output buffer
---@param history crash_recorder_history?
---@return integer
local function row_bytes(history)
	if not history then return 0 end
	return history_layout.CAPACITY * ROW_BYTES + history_layout.KEY_TIERS * history_layout.KEY_CAPACITY * KEY_ROW_BYTES
end

---Reserves the output buffer, literal strings and an address-to-name index
---@param history crash_recorder_history?
---@param symbol_ranges crash_recorder_symbols
---@param modules crash_recorder_loaded_module[]
---@return integer
function live_log.bytes(history, symbol_ranges, modules)
	local bytes = TEXT_BYTES + SUMMARY_BYTES + (history and history.name_count * live_log_calls.NAME_ENTRY_BYTES or 0) + row_bytes(history)
	for _, ranges in ipairs({ symbol_ranges.functions, symbol_ranges.vtables, symbol_ranges.exports }) do
		for _, range in ipairs(ranges) do
			bytes = bytes + #range.name + live_log_native.RANGE_BYTES + 1
		end
	end
	for _, module in ipairs(modules) do
		bytes = bytes + #module.label + live_log_native.RANGE_BYTES + 1
	end
	return bytes
end

---Copies one NUL-terminated literal into the pool
---@param pool crash_live_log_pool
---@param text string
---@return number address
local function add_literal(pool, text)
	assert(pool.offset + #text + 1 <= TEXT_BYTES, "Too many crash log literals")
	local address = win32.address_of(pool.buffer + pool.offset)
	ffi.copy(pool.buffer + pool.offset, text .. "\0", #text + 1)
	pool.offset = pool.offset + #text + 1
	return address
end

---Takes the next bytes of the pool
---@param pool crash_live_log_pool
---@param size integer
---@return number address
local function take(pool, size)
	local address = win32.address_of(pool.buffer + pool.offset)
	pool.offset = pool.offset + size
	return address
end

---Copies every literal the handler prints
---@param pool crash_live_log_pool
---@return table<integer, number> exceptions
---@return crash_live_log_literals literals
---@return number[] register_names
---@return number[] register_notes
local function copy_literals(pool)
	local exceptions, literals = {}, {}
	for code, name in pairs(live_log.EXCEPTIONS) do
		exceptions[code] = add_literal(pool, name)
	end
	for _, table in ipairs({ LITERALS, live_log_lua_stack.LITERALS }) do
		for name, value in pairs(table) do
			literals[name] = add_literal(pool, value)
		end
	end
	local register_names, register_notes = {}, {}
	for index, register in ipairs(minidump.CONTEXT_REGISTERS) do
		register_names[index] = add_literal(pool, " " .. register.name .. "=")
		register_notes[index] = add_literal(pool, "  (" .. register.name .. ")")
	end
	return exceptions, literals, register_names, register_notes
end

---Reserves the handler's scratch after the literals, dword aligned
---@param pool crash_live_log_pool
---@return crash_live_log_scratch
local function reserve_scratch(pool)
	pool.offset = pool.offset + (DWORD_BYTES - pool.offset % DWORD_BYTES) % DWORD_BYTES
	local reserved = {
		scratch = take(pool, live_log_objects.SCRATCH_BYTES),
		entity_bits = take(pool, ENTITY_BITS_BYTES),
		regions = take(pool, live_log_native.REGION_COUNT_BYTES + live_log_native.REGION_SLOTS * live_log_native.REGION_BYTES),
		lua_header = take(pool, live_log_native.LUA_STATE_HEADER_BYTES),
		script_text = take(pool, SCRIPT_TEXT_BYTES),
		lua_stack = take(pool, live_log_lua_stack.SCRATCH_BYTES),
	}
	assert(pool.offset <= TEXT_BYTES, "Too many crash log literals")
	return reserved
end

---lua_type and lua_tolstring, which the exit report calls on a panicking state. Both or neither.
---@return number? lua_type
---@return number? lua_tolstring
local function lua_text_api()
	local lua_type = win32.procedure_address("lua51.dll", "lua_type")
	local lua_tolstring = win32.procedure_address("lua51.dll", "lua_tolstring")
	if lua_type and lua_tolstring then return lua_type, lua_tolstring end
	return nil, nil
end

---Points into the dump's copy of the name dictionary and builds a compact lookup table from it
---@param buffer ffi.cdata*
---@param history crash_recorder_history
---@param snapshot number the dump's history stream
local function prepare_names(buffer, history, snapshot)
	local names = ffi.cast("uint32_t*", buffer)
	local source = ffi.cast("const uint8_t*", snapshot + history_layout.SNAPSHOT_BYTES)
	local position = 0
	for index = 0, history.name_count - 1 do
		local finish = assert(history.names:find("\0", position + DWORD_BYTES + 1, true))
		names[index * NAME_ENTRY_DWORDS] = win32.read_dword(source, position)
		names[index * NAME_ENTRY_DWORDS + 1] = win32.address_of(source + position + DWORD_BYTES)
		position = finish
	end
end

---Where lua51.dll lies among the startup modules
---@param modules crash_recorder_loaded_module[]
---@return number? base
---@return integer? size
local function lua_module(modules)
	for _, module in ipairs(modules) do
		if module.label:lower() == "lua51.dll" then return module.base, module.size end
	end
end

---The history's name table and where lua51.dll lies, for the Lua sections
---@param buffer ffi.cdata*
---@param history crash_recorder_history
---@param dump crash_recorder_dump
---@param modules crash_recorder_loaded_module[]
---@return crash_live_log_history
local function prepare_history(buffer, history, dump, modules)
	local prepared = { name_table = win32.address_of(buffer + TEXT_BYTES), name_count = history.name_count }
	prepared.lua_base, prepared.lua_size = lua_module(modules)
	prepare_names(buffer + TEXT_BYTES, history, assert(dump.history, "No history stream in the dump"))
	return prepared
end

---Stores sorted ranges and pointers to their prepared strings
---@param cursor crash_live_log_table_cursor
---@param ranges crash_recorder_symbol_range[]
---@return number table_address
---@return integer count
local function store_ranges(cursor, ranges)
	local entries = ffi.cast("uint32_t*", cursor.position)
	local base = win32.address_of(cursor.position)
	cursor.position = cursor.position + #ranges * live_log_native.RANGE_BYTES
	for index, range in ipairs(ranges) do
		local text = range.name
		local entry = (index - 1) * RANGE_DWORDS
		entries[entry], entries[entry + 1], entries[entry + 2] = range.start, range.limit, win32.address_of(cursor.position)
		ffi.copy(cursor.position, text .. "\0", #text + 1)
		cursor.position = cursor.position + #text + 1
	end
	return base, #ranges
end

---The game executable's range among the startup modules
---@param modules crash_recorder_loaded_module[]
---@return number? base
---@return integer? size
local function main_module(modules)
	local main_base = win32.address_of(ffi.C.GetModuleHandleA(nil))
	for _, module in ipairs(modules) do
		if module.base == main_base then return module.base, module.size end
	end
end

---The vtables that mark a LuaComponent, the class and its bases
---@param vtables crash_recorder_vtable_range[]
---@return crash_live_log_lua_component[]?
local function find_lua_components(vtables)
	local components = {}
	for _, vtable in ipairs(vtables) do
		if vtable.name == "LuaComponent" and #components < MAX_LUA_COMPONENT_VTABLES then
			components[#components + 1] = { vtable = vtable.start, object_offset = vtable.object_offset or 0 }
		end
	end
	return #components > 0 and components or nil
end

---Copies all literals and tables before a fault can reach the handler
---@param buffer ffi.cdata*
---@param dump crash_recorder_dump
---@param history crash_recorder_history?
---@param modules crash_recorder_loaded_module[]
---@param symbol_ranges crash_recorder_symbols
---@param engine crash_recorder_engine the main thread's ID and, when the scan found it, the updated-entity global
---@return crash_live_log_state
function live_log.prepare(buffer, dump, history, modules, symbol_ranges, engine)
	local output = win32.address_of(buffer + TEXT_BYTES + (history and history.name_count * live_log_calls.NAME_ENTRY_BYTES or 0))
	local pool = { buffer = buffer, offset = 0 }
	local exceptions, literals, register_names, register_notes = copy_literals(pool)
	local reserved = reserve_scratch(pool)
	local lua_type, lua_tolstring = lua_text_api()
	local lua_base, lua_size = lua_module(modules)
	live_log_lua_stack.prepare(reserved.lua_stack)
	local cursor = { position = ffi.cast("uint8_t*", output) + SUMMARY_BYTES + row_bytes(history) }
	local main_base, main_size = main_module(modules)
	local modules_table, module_count = store_ranges(cursor, symbols.module_ranges(modules))
	local symbols_table, symbol_count = store_ranges(cursor, symbol_ranges.functions)
	local vtables_table, vtable_count = store_ranges(cursor, symbol_ranges.vtables)
	local exports_table, export_count = store_ranges(cursor, symbol_ranges.exports)
	local lua_script_offset = symbol_ranges.lua_script_offset
	return {
		output = output,
		exceptions = exceptions,
		literals = literals,
		register_names = register_names,
		register_notes = register_notes,
		scratch = reserved.scratch,
		entity_bits = reserved.entity_bits,
		regions = reserved.regions,
		lua_header = reserved.lua_header,
		script_text = reserved.script_text,
		lua_stack = reserved.lua_stack,
		main_thread = engine.main_thread,
		updated_entity = engine.updated_entity,
		lua_type = lua_type,
		lua_tolstring = lua_tolstring,
		lua_base = lua_base,
		lua_size = lua_size,
		history = history and prepare_history(buffer, history, dump, modules),
		main_base = main_base,
		main_size = main_size,
		modules = modules_table,
		module_count = module_count,
		symbols = symbols_table,
		symbol_count = symbol_count,
		vtables = vtables_table,
		vtable_count = vtable_count,
		exports = exports_table,
		export_count = export_count,
		lua_script_offset = lua_script_offset,
		lua_components = lua_script_offset and find_lua_components(symbol_ranges.vtables) or nil,
	}
end

---Names a code region outside every module in the next free slot of the table prepare() reserved. The count
---is written last, so a fault meanwhile sees either the old list or the new one.
---@param table_address number
---@param start number
---@param size integer
---@param name string
function live_log.add_region(table_address, start, size, name)
	local count = ffi.cast("uint32_t*", table_address)
	if count[0] >= live_log_native.REGION_SLOTS then return end
	local entry = ffi.cast("uint8_t*", table_address) + live_log_native.REGION_COUNT_BYTES + count[0] * live_log_native.REGION_BYTES
	local bounds = ffi.cast("uint32_t*", entry)
	bounds[0], bounds[1] = start, start + size
	local text = name:sub(1, live_log_native.REGION_BYTES - live_log_native.REGION_NAME - 1)
	ffi.copy(entry + live_log_native.REGION_NAME, text .. "\0", #text + 1)
	count[0] = count[0] + 1
end

---@class crash_live_log_sections
---@field fault number
---@field registers number
---@field stack number
---@field objects number|false
---@field entity_bits number|false
---@field calls crash_live_log_call_sections?

---Calls each section in report order and returns the text's length in EAX
---@param context crash_live_log_context
---@param sections crash_live_log_sections
---@return number entry_address
local function emit_entry(context, sections)
	local assembler, output = context.assembler, context.state.output
	local entry = assembler:begin_routine()
	assembler:push(ebx)
	assembler:push(esi)
	assembler:push(edi)
	assembler:mov(edi, output)
	assembler:cld()
	if sections.entity_bits then assembler:call(sections.entity_bits) end
	assembler:call(sections.fault)
	assembler:call(sections.registers)
	assembler:call(sections.stack)
	if sections.objects then assembler:call(sections.objects) end
	local calls = sections.calls
	if calls then
		if calls.active then assembler:call(calls.active) end
		for _, key_history in ipairs(calls.key_histories) do
			assembler:call(key_history)
		end
		assembler:call(calls.history)
	else
		context.write.text(context.literals.history_off)
	end
	assembler:mov(eax, edi)
	assembler:sub(eax, output)
	assembler:pop(edi)
	assembler:pop(esi)
	assembler:pop(ebx)
	assembler:ret()
	return entry
end

---Emits the frame walk's fallback for code without frame pointers, which needs the game executable's range
---@param context crash_live_log_context
---@param native_location number
---@return number|false entry_address
local function emit_resync(context, native_location)
	local main_base, main_size = context.state.main_base, context.state.main_size
	if not (main_base and main_size) then return false end
	local is_return = live_log_native.emit_return_check(context, main_base, main_size)
	return live_log_native.emit_resync(context, native_location, is_return)
end

---Fills the reusable text buffer from the saved exception and history
---@param assembler x86_assembler
---@param dump crash_recorder_dump
---@param state crash_live_log_state
---@param hex number the handler's eight-digit hex routine
---@param read_memory number ReadProcessMemory
---@return number entry_address
function live_log.generate(assembler, dump, state, hex, read_memory)
	local copy = live_log_text.emit_copy(assembler)
	local decimal = live_log_text.emit_decimal(assembler)
	local context = {
		assembler = assembler,
		dump = dump,
		state = state,
		literals = state.literals,
		write = live_log_text.new_writers(assembler, copy, decimal, hex, state.literals.hex),
		copy = copy,
		decimal = decimal,
		hex = hex,
		read_memory = read_memory,
	}
	-- Emission order fixes each routine's address, so each is emitted on its own line
	local calls = dump.history and state.history and live_log_calls.emit(context, state.history) or nil
	local find_range = live_log_native.emit_find_range(assembler)
	local short_hex = live_log_text.emit_short_hex(context)
	local native_location = live_log_native.emit_native_location(context, find_range, short_hex)
	local error_text = live_log_text.emit_source(assembler, LUA_ERROR_BYTES)
	local lua_exit = live_log_native.emit_lua_exit(context, error_text)
	local lua_stack = live_log_lua_stack.emit(context)
	local fault = live_log_native.emit_fault(context, native_location, lua_exit, lua_stack)
	local resync = emit_resync(context, native_location)
	local stack = live_log_native.emit_stack(context, native_location, resync)
	local registers = live_log_native.emit_registers(context)
	local objects = state.vtable_count > 0 and live_log_objects.emit_objects(context, find_range)
	local entity_bits = state.updated_entity and live_log_native.emit_entity_bits(context, state.updated_entity)
	return emit_entry(context, {
		fault = fault,
		registers = registers,
		stack = stack,
		objects = objects,
		entity_bits = entity_bits or false,
		calls = calls,
	})
end

return live_log
