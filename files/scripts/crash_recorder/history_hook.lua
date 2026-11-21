-- The machine code around the record routine. A lua_pcall hook turns on LuaJIT's C-function wrapper in each VM; the
-- wrapper sends calls into the game executable that are not routine queries to the record routine, which records
-- them before forwarding, so calls whose effects are deferred are recorded too. The snapshot routine copies the
-- rings into the dump at a fault.
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module
local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module
local luajit_abi = dofile_once("mods/debug_helper/files/scripts/shared/luajit_abi.lua") ---@type luajit_abi_module
local history_layout = dofile_once("mods/debug_helper/files/scripts/crash_recorder/history_layout.lua") ---@type crash_recorder_history_layout_module
local history_record = dofile_once("mods/debug_helper/files/scripts/crash_recorder/history_record.lua") ---@type crash_recorder_history_record_module

local eax, ecx, edx, ebx = x86.eax, x86.ecx, x86.edx, x86.ebx
local esi, edi, esp = x86.esi, x86.edi, x86.esp
local at, at_address = x86.at, x86.at_address

local DWORD_BYTES, DWORD_SHIFT = 4, 2
local STACK_TOP = -1
local STATE_SLOTS = 256
local STATE_HASH_SHIFT_HIGH = 16 -- independent states often start at the same page offset
local SPIN_ATTEMPTS = 16
-- Plain C functions: the first argument above the return address, then the second
local FIRST_ARGUMENT, SECOND_ARGUMENT = 4, 8
local FIRST_ARGUMENT_AFTER_PUSH = FIRST_ARGUMENT + DWORD_BYTES
local SNAPSHOT_DESTINATION = 12 -- the snapshot routine's argument, above the two saved registers

---@class crash_recorder_history_code
---@field code string
---@field pcall_entry number
---@field close_entry number
---@field snapshot number

---@class crash_recorder_history_hook_module
local history_hook = {}

---Makes a nonblocking, crash-time snapshot with the same lock as the writers
---@param assembler x86_assembler
---@param block crash_recorder_history_block
---@param imports crash_recorder_history_imports
---@return number entry_address
local function emit_snapshot(assembler, block, imports)
	local entry = assembler:begin_routine()
	assembler:push(esi)
	assembler:push(edi)
	assembler:mov(edi, at(esp, SNAPSHOT_DESTINATION))
	assembler:mov(edx, SPIN_ATTEMPTS)
	assembler:mov(ecx, 1)
	assembler:label("acquire")
	assembler:xor(eax, eax)
	assembler:lock_cmpxchg(at_address(block.lock), ecx)
	assembler:je("copy")
	assembler:pause() -- for a concurrent publisher
	assembler:dec(edx)
	assembler:jne("acquire")
	assembler:mov(at(edi, history_layout.SNAPSHOT_STATUS), history_layout.STATUS_BUSY)
	assembler:jmp("done")
	assembler:label("copy")
	assembler:call(imports.GetTickCount)
	assembler:mov(at_address(block.snapshot + history_layout.SNAPSHOT_TICK), eax)
	assembler:mov(esi, block.snapshot)
	assembler:mov(ecx, history_layout.SNAPSHOT_BYTES / DWORD_BYTES)
	assembler:cld()
	assembler:rep_movsd()
	assembler:mov(at_address(block.lock), 0)
	assembler:label("done")
	assembler:pop(edi)
	assembler:pop(esi)
	assembler:ret()
	return entry
end

---Skips known routine queries before doing any stack or argument inspection
---@param assembler x86_assembler
---@param entries number
---@param record number
local function emit_engine_filter(assembler, entries, record)
	history_layout.emit_address_hash(assembler)
	history_layout.emit_filter_slot(assembler, entries)
	assembler:mov(edx, at(edx))
	assembler:cmp(edx, eax)
	assembler:je("forward")
	assembler:test(edx, edx)
	assembler:je("record")
	assembler:inc(ecx)
	assembler:jmp("probe")
	assembler:label("record")
	assembler:mov(eax, record)
	assembler:label("forward")
	assembler:jmp(eax)
end

---Filters external C functions, then checks the startup table of routine queries
---@param assembler x86_assembler
---@param image win32_loaded_image
---@param record number
---@param filter_entries number
---@return number entry_address
local function emit_wrapper(assembler, image, record, filter_entries)
	local entry = assembler:begin_routine()
	assembler:mov(eax, at(esp, SECOND_ARGUMENT))
	for index, section in ipairs(image.code_sections) do
		local lower = image.image_base + section.relative_address
		local next_section = "next_section_" .. index
		assembler:cmp(eax, lower)
		assembler:jb(next_section)
		assembler:cmp(eax, lower + section.size)
		assembler:jae(next_section)
		assembler:jmp("engine")
		assembler:label(next_section)
	end
	assembler:jmp(eax)
	assembler:label("engine")
	emit_engine_filter(assembler, filter_entries, record)
	return entry
end

---Sets the wrapper in a protected C call so even a failed installation restores the Lua stack
---@param assembler x86_assembler
---@param imports crash_recorder_history_imports
---@param wrapper number
---@return number entry_address
local function emit_enable(assembler, imports, wrapper)
	local entry = assembler:begin_routine()
	assembler:push(ebx)
	assembler:mov(ebx, at(esp, FIRST_ARGUMENT_AFTER_PUSH))
	assembler:call_cdecl(imports.lua_pushlightuserdata, ebx, wrapper)
	assembler:call_cdecl(imports.luaJIT_setmode, ebx, STACK_TOP, luajit_abi.LUAJIT_MODE_WRAPCFUNC + luajit_abi.LUAJIT_MODE_ON)
	assembler:xor(eax, eax)
	assembler:pop(ebx)
	assembler:ret()
	return entry
end

---Hashes the first C argument (the Lua state) to a small cache of initialized states
---@param assembler x86_assembler
---@param block crash_recorder_history_block
local function emit_state_index(assembler, block)
	assembler:mov(eax, at(esp, FIRST_ARGUMENT))
	history_layout.emit_address_hash(assembler, STATE_HASH_SHIFT_HIGH)
	assembler:and_(ecx, STATE_SLOTS - 1)
	assembler:shl(ecx, DWORD_SHIFT)
	assembler:add(ecx, block.states)
end

---Installs on entry to Lua, then tail-calls the previous owner of the import
---@param assembler x86_assembler
---@param block crash_recorder_history_block
---@param imports crash_recorder_history_imports
---@param enable number
---@param original number
---@return number entry_address
local function emit_pcall(assembler, block, imports, enable, original)
	local entry = assembler:begin_routine()
	emit_state_index(assembler, block)
	assembler:cmp(at(ecx), eax)
	assembler:je("forward")
	assembler:push(ebx)
	assembler:push(esi)
	assembler:push(edi)
	assembler:mov(ebx, eax)
	assembler:mov(esi, ecx)
	assembler:mov(eax, x86.fs_at(win32.TEB_LAST_ERROR))
	assembler:push(eax)
	assembler:call_cdecl(imports.lua_gettop, ebx)
	assembler:mov(edi, eax)
	assembler:call_cdecl(imports.lua_cpcall, ebx, enable, 0)
	assembler:test(eax, eax)
	assembler:jne("restore_top")
	assembler:mov(at(esi), ebx)
	assembler:jmp("restore_registers")
	assembler:label("restore_top")
	assembler:call_cdecl(imports.lua_settop, ebx, edi)
	assembler:label("restore_registers")
	assembler:pop(eax)
	assembler:mov(x86.fs_at(win32.TEB_LAST_ERROR), eax)
	assembler:pop(edi)
	assembler:pop(esi)
	assembler:pop(ebx)
	assembler:label("forward")
	assembler:mov(eax, original)
	assembler:jmp(eax)
	return entry
end

---Invalidates the cache before Lua can reuse a closed state's address
---@param assembler x86_assembler
---@param block crash_recorder_history_block
---@param original number
---@return number entry_address
local function emit_close(assembler, block, original)
	local entry = assembler:begin_routine()
	emit_state_index(assembler, block)
	assembler:xor(edx, edx)
	assembler:lock_cmpxchg(at(ecx), edx)
	assembler:mov(eax, original)
	assembler:jmp(eax)
	return entry
end

---Generates the hook's code at base
---@param base number
---@param block crash_recorder_history_block
---@param imports crash_recorder_history_imports
---@param image win32_loaded_image the game executable
---@param pcall_original number
---@param close_original number
---@return crash_recorder_history_code
function history_hook.generate(base, block, imports, image, pcall_original, close_original)
	local assembler = x86.new_assembler(base)
	-- Emission order fixes each routine's address, so each is emitted on its own line
	local record = history_record.emit(assembler, block, imports)
	local wrapper = emit_wrapper(assembler, image, record, block.filter_entries)
	local enable = emit_enable(assembler, imports, wrapper)
	local pcall_entry = emit_pcall(assembler, block, imports, enable, pcall_original)
	local close_entry = emit_close(assembler, block, close_original)
	local snapshot = emit_snapshot(assembler, block, imports)
	return { code = assembler:finish(), pcall_entry = pcall_entry, close_entry = close_entry, snapshot = snapshot }
end

return history_hook
