-- The record routine: captures one Lua call into the engine before it runs (the calling Lua file and line, the
-- numeric arguments, and for key calls a string argument and the callers) and publishes it to the rings.
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module
local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module
local luajit_abi = dofile_once("mods/debug_helper/files/scripts/shared/luajit_abi.lua") ---@type luajit_abi_module
local history_layout = dofile_once("mods/debug_helper/files/scripts/crash_recorder/history_layout.lua") ---@type crash_recorder_history_layout_module

local eax, ecx, edx, ebx = x86.eax, x86.ecx, x86.edx, x86.ebx
local esi, edi, ebp, esp = x86.esi, x86.edi, x86.ebp, x86.esp
local at, at_address = x86.at, x86.at_address

local DWORD_BYTES, DWORD_SHIFT = 4, 2
local CAPACITY, KEY_CAPACITY = history_layout.CAPACITY, history_layout.KEY_CAPACITY
local ENTRY_BYTES, KEY_ENTRY_BYTES = history_layout.ENTRY_BYTES, history_layout.KEY_ENTRY_BYTES
local KEY_TEXT_BYTES, SOURCE_BYTES = history_layout.KEY_TEXT_BYTES, history_layout.SOURCE_BYTES
local ARGUMENT_COUNT, ARGUMENT_BYTES = history_layout.ARGUMENT_COUNT, history_layout.ARGUMENT_BYTES
local ARGUMENT_DWORDS = ARGUMENT_COUNT * ARGUMENT_BYTES / DWORD_BYTES
local NUMERIC_FLAGS = { history_layout.FIRST_NUMERIC, history_layout.SECOND_NUMERIC }
local KEY_LOCAL_BYTES = KEY_ENTRY_BYTES - history_layout.KEY_REPEATS - DWORD_BYTES -- Text and callers, laid out as in the entry.
local MAX_FRAME_LEVEL = 16 -- how far up past C frames the scan looks for a Lua frame
local VFS_ROOTS = { "mods", "data" } -- Noita's bare chunk names start with one of these, then a separator
local VFS_ROOT_LENGTH = 4
-- The record routine's frame: the wrapper's arguments above EBP, its locals below
local WRAPPED_STATE, WRAPPED_FUNCTION = 8, 12
local FUNCTION_AFTER_LEAVE = 8 -- the same argument once EBP is popped
local LUA_DEBUG = -128
local FRAME_LEVEL = -132
local SOURCE = -136
local LINE = -140
local NUMERIC = -144
local ARGUMENTS = -160
local TICK = -164
local LAST_ERROR = -168
local KEY_TIER = -172 -- Zero for ordinary calls, otherwise the tier plus one.
local CALLERS_LEFT = -176
local KEY_LOCAL = CALLERS_LEFT - KEY_LOCAL_BYTES

---@class crash_recorder_history_imports
---@field lua_getstack number
---@field lua_getinfo number
---@field lua_type number
---@field lua_tonumber number
---@field lua_tolstring number
---@field lua_gettop number
---@field lua_settop number
---@field lua_cpcall number
---@field lua_pushlightuserdata number
---@field luaJIT_setmode number
---@field GetTickCount number

---@class crash_recorder_history_block
---@field lock number
---@field states number
---@field snapshot number
---@field mode number lua_getinfo's "Sl"
---@field filter_entries number routine queries the wrapper forwards without recording
---@field key_entries number key calls, with their tier in the value table

---@class crash_recorder_history_record_routines
---@field scan_frame number
---@field arguments number
---@field key_text number
---@field key_callers number
---@field publish number

---@class crash_recorder_history_record_module
local history_record = {}

---Copies at most ECX bytes from ESI to EDI, stopping at a NUL
---@param assembler x86_assembler
---@param next_byte string
---@param copied string
local function emit_bounded_copy(assembler, next_byte, copied)
	assembler:label(next_byte)
	assembler:lodsb()
	assembler:test(x86.al, x86.al)
	assembler:je(copied)
	assembler:stosb()
	assembler:dec(ecx)
	assembler:jne(next_byte)
	assembler:label(copied)
end

---Jumps to the label unless Lua argument index holds the given type
---@param assembler x86_assembler
---@param imports crash_recorder_history_imports
---@param index integer
---@param lua_type integer
---@param skip string
local function emit_skip_unless_type(assembler, imports, index, lua_type, skip)
	assembler:call_cdecl(imports.lua_type, ebx, index)
	assembler:cmp(eax, lua_type)
	assembler:jne(skip)
end

---Accepts file paths, including Noita's bare VFS names. A loadstring source can contain script text.
---@param assembler x86_assembler
local function emit_file_source(assembler)
	assembler:cmp(x86.byte_at(eax), string.byte("@"))
	assembler:jne("bare_path")
	assembler:inc(eax)
	assembler:jmp("file_path")
	assembler:label("bare_path")
	for _, root in ipairs(VFS_ROOTS) do
		for index = 1, VFS_ROOT_LENGTH do
			assembler:cmp(x86.byte_at(eax, index - 1), root:byte(index))
			assembler:jne("after_" .. root)
		end
		assembler:jmp("path_separator")
		assembler:label("after_" .. root)
	end
	assembler:ret()
	assembler:label("path_separator")
	assembler:cmp(x86.byte_at(eax, VFS_ROOT_LENGTH), string.byte("/"))
	assembler:je("file_path")
	assembler:cmp(x86.byte_at(eax, VFS_ROOT_LENGTH), string.byte("\\"))
	assembler:jne("done")
	assembler:label("file_path")
	assembler:mov(at(ebp, SOURCE), eax)
end

---Finds the next Lua frame at or above FRAME_LEVEL, skipping C frames such as a protected call
---@param assembler x86_assembler
---@param imports crash_recorder_history_imports
---@param mode number
---@return number entry_address
local function emit_scan_frame(assembler, imports, mode)
	local entry = assembler:begin_routine()
	assembler:mov(at(ebp, SOURCE), 0)
	assembler:mov(at(ebp, LINE), 0)
	assembler:label("frame")
	assembler:lea(eax, at(ebp, LUA_DEBUG))
	assembler:call_cdecl(imports.lua_getstack, ebx, at(ebp, FRAME_LEVEL), eax)
	assembler:test(eax, eax)
	assembler:jne("read_frame")
	assembler:ret()
	assembler:label("read_frame")
	assembler:lea(eax, at(ebp, LUA_DEBUG))
	assembler:call_cdecl(imports.lua_getinfo, ebx, mode, eax)
	assembler:test(eax, eax)
	assembler:jne("read_line")
	assembler:ret()
	assembler:label("read_line")
	assembler:mov(eax, at(ebp, LUA_DEBUG + luajit_abi.LUA_DEBUG_WHAT))
	assembler:cmp(x86.byte_at(eax), string.byte("C"))
	assembler:jne("lua_frame")
	assembler:inc(at(ebp, FRAME_LEVEL))
	assembler:cmp(at(ebp, FRAME_LEVEL), MAX_FRAME_LEVEL)
	assembler:jb("frame")
	assembler:ret()
	assembler:label("lua_frame")
	assembler:mov(eax, at(ebp, LUA_DEBUG + luajit_abi.LUA_DEBUG_CURRENT_LINE))
	assembler:mov(at(ebp, LINE), eax)
	assembler:mov(eax, at(ebp, LUA_DEBUG + luajit_abi.LUA_DEBUG_SOURCE))
	assembler:test(eax, eax)
	assembler:je("done")
	emit_file_source(assembler)
	assembler:label("done")
	assembler:ret()
	return entry
end

---Reads numbers without converting strings or touching the Lua stack
---@param assembler x86_assembler
---@param imports crash_recorder_history_imports
---@return number entry_address
local function emit_arguments(assembler, imports)
	local entry = assembler:begin_routine()
	assembler:xor(eax, eax)
	assembler:mov(at(ebp, NUMERIC), eax)
	for index = 1, ARGUMENT_COUNT do
		local target = ARGUMENTS + (index - 1) * ARGUMENT_BYTES
		assembler:mov(at(ebp, target), eax)
		assembler:mov(at(ebp, target + DWORD_BYTES), eax)
	end
	for index = 1, ARGUMENT_COUNT do
		local label = "skip_argument_" .. index
		emit_skip_unless_type(assembler, imports, index, luajit_abi.LUA_TNUMBER, label)
		assembler:call_cdecl(imports.lua_tonumber, ebx, index)
		assembler:fstp_qword(at(ebp, ARGUMENTS + (index - 1) * ARGUMENT_BYTES))
		assembler:add(at(ebp, NUMERIC), NUMERIC_FLAGS[index])
		assembler:label(label)
	end
	assembler:ret()
	return entry
end

---Copies the frame's source path into the entry at EDI, bounded by the entry's source field, with its NUL
---@param assembler x86_assembler
local function emit_publish_source(assembler)
	assembler:mov(esi, at(ebp, SOURCE))
	assembler:xor(eax, eax)
	assembler:test(esi, esi)
	assembler:je("end_source")
	assembler:mov(edx, edi)
	assembler:mov(edi, esi)
	assembler:mov(ecx, SOURCE_BYTES - 1)
	assembler:repne_scasb()
	assembler:mov(edi, edx)
	assembler:mov(edx, SOURCE_BYTES - 1)
	assembler:sub(edx, ecx)
	assembler:mov(ecx, edx)
	assembler:rep_movsb()
	assembler:label("end_source")
	assembler:stosb()
end

---Copies the data with the publication lock held. No Lua or Windows calls can run here.
---@param assembler x86_assembler
---@param block crash_recorder_history_block
---@param publish_key number
---@return number entry_address
local function emit_publish(assembler, block, publish_key)
	local sequence = at_address(block.snapshot + history_layout.SNAPSHOT_SEQUENCE)
	local entry = assembler:begin_routine()
	assembler:mov(ebx, sequence)
	assembler:mov(edi, ebx)
	assembler:and_(edi, CAPACITY - 1)
	assembler:imul(edi, edi, ENTRY_BYTES)
	assembler:add(edi, block.snapshot + history_layout.SNAPSHOT_ENTRIES)
	assembler:push(edi)
	assembler:mov(eax, at(ebp, WRAPPED_FUNCTION))
	assembler:mov(at(edi, history_layout.ENTRY_TARGET), eax)
	assembler:mov(eax, at(ebp, TICK))
	assembler:mov(at(edi, history_layout.ENTRY_TICK), eax)
	assembler:mov(eax, x86.fs_at(win32.TEB_THREAD_ID))
	assembler:mov(at(edi, history_layout.ENTRY_THREAD), eax)
	assembler:mov(eax, at(ebp, LINE))
	assembler:mov(at(edi, history_layout.ENTRY_LINE), eax)
	assembler:add(edi, history_layout.ENTRY_ARGUMENTS)
	assembler:lea(esi, at(ebp, ARGUMENTS))
	assembler:mov(ecx, ARGUMENT_DWORDS)
	assembler:cld()
	assembler:rep_movsd()
	assembler:mov(eax, at(ebp, NUMERIC))
	assembler:stosd()
	emit_publish_source(assembler)
	-- The second lap keeps the buffer-full bit set indefinitely.
	assembler:inc(ebx)
	assembler:cmp(ebx, CAPACITY * 2)
	assembler:jne("commit")
	assembler:mov(ebx, CAPACITY)
	assembler:label("commit")
	assembler:mov(sequence, ebx)
	assembler:pop(esi)
	assembler:cmp(at(ebp, KEY_TIER), 0)
	assembler:je("unlock")
	assembler:call(publish_key)
	assembler:label("unlock")
	assembler:mov(at_address(block.lock), 0)
	assembler:ret()
	return entry
end

---Compares the call at ESI and its key text with the tier's newest entry at EDI. ZF is set when they match.
---@param assembler x86_assembler
local function emit_compare_newest(assembler)
	assembler:push(ecx)
	assembler:push(esi)
	assembler:push(edi)
	assembler:mov(ebx, at(esi, history_layout.ENTRY_TARGET))
	assembler:cmp(ebx, at(edi, history_layout.ENTRY_TARGET))
	assembler:jne("differ")
	assembler:mov(ebx, at(esi, history_layout.ENTRY_LINE))
	assembler:cmp(ebx, at(edi, history_layout.ENTRY_LINE))
	assembler:jne("differ")
	assembler:add(esi, history_layout.ENTRY_ARGUMENTS)
	assembler:add(edi, history_layout.ENTRY_ARGUMENTS)
	assembler:mov(ecx, ARGUMENT_DWORDS + 1) -- Both numeric arguments and their presence bits.
	assembler:cld()
	assembler:repe_cmpsd()
	assembler:jne("differ")
	assembler:mov(edi, at(esp))
	assembler:add(edi, history_layout.KEY_TEXT)
	assembler:lea(esi, at(ebp, KEY_LOCAL))
	assembler:mov(ecx, KEY_TEXT_BYTES / DWORD_BYTES)
	assembler:repe_cmpsd()
	assembler:label("differ")
	assembler:pop(edi)
	assembler:pop(esi)
	assembler:pop(ecx)
end

---Appends the call at ESI to the tier's ring at EAX, with its key text and callers. EDX is the tier's sequence.
---@param assembler x86_assembler
local function emit_append_key(assembler)
	assembler:mov(ebx, ecx)
	assembler:mov(edi, ecx)
	assembler:and_(edi, KEY_CAPACITY - 1)
	assembler:imul(edi, edi, KEY_ENTRY_BYTES)
	assembler:add(edi, eax)
	assembler:mov(ecx, ENTRY_BYTES / DWORD_BYTES)
	assembler:cld()
	assembler:rep_movsd()
	assembler:mov(eax, 1)
	assembler:stosd()
	assembler:lea(esi, at(ebp, KEY_LOCAL))
	assembler:mov(ecx, KEY_LOCAL_BYTES / DWORD_BYTES)
	assembler:rep_movsd()
	assembler:inc(ebx)
	assembler:cmp(ebx, KEY_CAPACITY * 2)
	assembler:jne("commit")
	assembler:mov(ebx, KEY_CAPACITY)
	assembler:label("commit")
	assembler:mov(at(edx), ebx)
end

---Adds the call at ESI to its tier, or counts it as a repeat of that tier's newest entry. Lock held.
---@param assembler x86_assembler
---@param block crash_recorder_history_block
---@return number entry_address
local function emit_publish_key(assembler, block)
	local entry = assembler:begin_routine()
	assembler:mov(eax, at(ebp, KEY_TIER))
	assembler:dec(eax)
	assembler:mov(edx, eax)
	assembler:shl(edx, DWORD_SHIFT)
	assembler:add(edx, block.snapshot + history_layout.SNAPSHOT_KEY_SEQUENCES)
	assembler:imul(eax, eax, KEY_CAPACITY * KEY_ENTRY_BYTES)
	assembler:add(eax, block.snapshot + history_layout.SNAPSHOT_KEY_ENTRIES)
	assembler:mov(ecx, at(edx))
	assembler:test(ecx, ecx)
	assembler:je("new")
	assembler:lea(edi, at(ecx, -1))
	assembler:and_(edi, KEY_CAPACITY - 1)
	assembler:imul(edi, edi, KEY_ENTRY_BYTES)
	assembler:add(edi, eax)
	emit_compare_newest(assembler)
	assembler:jne("new")
	assembler:inc(at(edi, history_layout.KEY_REPEATS))
	assembler:mov(ebx, at(esi, history_layout.ENTRY_TICK))
	assembler:mov(at(edi, history_layout.ENTRY_TICK), ebx)
	assembler:ret()
	assembler:label("new")
	emit_append_key(assembler)
	assembler:ret()
	return entry
end

---Copies the first string argument of a key call, which is usually a file or component name, then returns
---@param assembler x86_assembler
---@param imports crash_recorder_history_imports
local function emit_key_string(assembler, imports)
	for index = 1, ARGUMENT_COUNT do
		local skip = "skip_argument_" .. index
		-- A string makes lua_tolstring return it without converting in place
		emit_skip_unless_type(assembler, imports, index, luajit_abi.LUA_TSTRING, skip)
		assembler:call_cdecl(imports.lua_tolstring, ebx, index, 0)
		assembler:test(eax, eax)
		assembler:je(skip)
		assembler:mov(esi, eax)
		assembler:lea(edi, at(ebp, KEY_LOCAL))
		assembler:mov(ecx, KEY_TEXT_BYTES - 1)
		emit_bounded_copy(assembler, "next_byte_" .. index, "copied_" .. index)
		assembler:ret()
		assembler:label(skip)
	end
end

---Flags key calls with their tier and copies their first string argument
---@param assembler x86_assembler
---@param imports crash_recorder_history_imports
---@param key_entries number
---@return number entry_address
local function emit_key_text(assembler, imports, key_entries)
	local entry = assembler:begin_routine()
	assembler:mov(at(ebp, KEY_TIER), 0)
	assembler:mov(eax, at(ebp, WRAPPED_FUNCTION))
	history_layout.emit_address_hash(assembler)
	history_layout.emit_filter_slot(assembler, key_entries)
	assembler:cmp(eax, at(edx))
	assembler:je("key")
	assembler:cmp(at(edx), 0)
	assembler:jne("next_slot")
	assembler:ret()
	assembler:label("next_slot")
	assembler:inc(ecx)
	assembler:jmp("probe")
	assembler:label("key")
	assembler:mov(eax, at(edx, history_layout.FILTER_VALUES))
	assembler:inc(eax)
	assembler:mov(at(ebp, KEY_TIER), eax)
	assembler:zero_dwords(at(ebp, KEY_LOCAL), KEY_LOCAL_BYTES / DWORD_BYTES)
	emit_key_string(assembler, imports)
	assembler:ret()
	return entry
end

---Copies the Lua frames above the call site, so a shared helper line still shows who used it
---@param assembler x86_assembler
---@param scan_frame number
---@return number entry_address
local function emit_key_callers(assembler, scan_frame)
	local entry = assembler:begin_routine()
	assembler:push(at(ebp, SOURCE))
	assembler:push(at(ebp, LINE))
	assembler:mov(at(ebp, CALLERS_LEFT), history_layout.KEY_CALLERS)
	assembler:lea(edi, at(ebp, KEY_LOCAL + KEY_TEXT_BYTES))
	assembler:label("caller")
	assembler:inc(at(ebp, FRAME_LEVEL))
	assembler:call(scan_frame)
	assembler:mov(esi, at(ebp, SOURCE))
	assembler:test(esi, esi)
	assembler:je("done")
	assembler:mov(eax, at(ebp, LINE))
	assembler:cld()
	assembler:stosd()
	assembler:push(edi)
	assembler:mov(ecx, SOURCE_BYTES - 1)
	emit_bounded_copy(assembler, "next_byte", "copied")
	assembler:pop(edi)
	assembler:add(edi, SOURCE_BYTES)
	assembler:sub(at(ebp, CALLERS_LEFT), 1)
	assembler:jne("caller")
	assembler:label("done")
	assembler:pop(eax)
	assembler:mov(at(ebp, LINE), eax)
	assembler:pop(eax)
	assembler:mov(at(ebp, SOURCE), eax)
	assembler:ret()
	return entry
end

---Records a call and preserves the target's original stack and LastError on entry
---@param assembler x86_assembler
---@param block crash_recorder_history_block
---@param imports crash_recorder_history_imports
---@param routines crash_recorder_history_record_routines
---@return number entry_address
local function emit_record(assembler, block, imports, routines)
	local entry = assembler:begin_routine()
	assembler:push(ebp)
	assembler:mov(ebp, esp)
	assembler:sub(esp, -KEY_LOCAL)
	assembler:push(ebx)
	assembler:push(esi)
	assembler:push(edi)
	assembler:mov(ebx, at(ebp, WRAPPED_STATE))
	assembler:mov(eax, x86.fs_at(win32.TEB_LAST_ERROR))
	assembler:mov(at(ebp, LAST_ERROR), eax)
	assembler:call(imports.GetTickCount)
	assembler:mov(at(ebp, TICK), eax)
	assembler:mov(at(ebp, FRAME_LEVEL), 1)
	assembler:call(routines.scan_frame)
	assembler:call(routines.arguments)
	assembler:call(routines.key_text)
	assembler:cmp(at(ebp, KEY_TIER), 0)
	assembler:je("publish")
	assembler:call(routines.key_callers)
	assembler:label("publish")
	assembler:try_lock(at_address(block.lock))
	assembler:jne("forward")
	assembler:call(routines.publish)
	assembler:label("forward")
	assembler:mov(eax, at(ebp, LAST_ERROR))
	assembler:mov(x86.fs_at(win32.TEB_LAST_ERROR), eax)
	assembler:pop(edi)
	assembler:pop(esi)
	assembler:pop(ebx)
	assembler:leave()
	assembler:jmp(at(esp, FUNCTION_AFTER_LEAVE)) -- same cdecl stack, engine function ignores the extra argument
	return entry
end

---Emits the record routine and the routines it calls
---@param assembler x86_assembler
---@param block crash_recorder_history_block
---@param imports crash_recorder_history_imports
---@return number record_entry
function history_record.emit(assembler, block, imports)
	-- Emission order fixes each routine's address, so each is emitted on its own line
	local scan_frame = emit_scan_frame(assembler, imports, block.mode)
	local arguments = emit_arguments(assembler, imports)
	local publish_key = emit_publish_key(assembler, block)
	local publish = emit_publish(assembler, block, publish_key)
	local key_text = emit_key_text(assembler, imports, block.key_entries)
	local key_callers = emit_key_callers(assembler, scan_frame)
	return emit_record(assembler, block, imports, {
		scan_frame = scan_frame,
		arguments = arguments,
		key_text = key_text,
		key_callers = key_callers,
		publish = publish,
	})
end

return history_record
