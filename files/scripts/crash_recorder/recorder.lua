-- Prepares the files and memory that the native handler keeps until process exit.
local ffi = require("ffi")
assert(ffi.os == "Windows" and ffi.abi("32bit"), "Windows x86 required")

local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module
local image_scanner = dofile_once("mods/debug_helper/files/scripts/shared/image_scanner.lua") ---@type image_scanner_module
local minidump = dofile_once("mods/debug_helper/files/scripts/crash_recorder/minidump.lua") ---@type crash_recorder_minidump_module
local observer = dofile_once("mods/debug_helper/files/scripts/crash_recorder/observer.lua") ---@type crash_recorder_observer_module
local live_log = dofile_once("mods/debug_helper/files/scripts/crash_recorder/live_log.lua") ---@type crash_live_log_module
local symbols = dofile_once("mods/debug_helper/files/scripts/crash_recorder/symbols.lua") ---@type crash_recorder_symbols_module

ffi.cdef([[
typedef struct {
	uint32_t attributes;
	uint32_t times[6];
	uint32_t size_high, size_low;
	uint32_t reserved[2];
	char name[260];
	char alternate_name[14];
} crash_recorder_find_data;
void* __stdcall FindFirstFileA(const char*, crash_recorder_find_data*);
int __stdcall FindNextFileA(void*, crash_recorder_find_data*);
int __stdcall FindClose(void*);
int __stdcall DeleteFileA(const char*);
uint32_t __stdcall GetModuleFileNameW(void*, uint16_t*, uint32_t);
uint32_t __stdcall GetTickCount(void);
uint32_t __stdcall GetLastError(void);
int __stdcall K32EnumProcessModules(void*, void**, uint32_t, uint32_t*);
int __stdcall K32GetModuleInformation(void*, void*, void*, uint32_t);
int __stdcall ReadProcessMemory(void*, const void*, void*, size_t, size_t*);
void* __stdcall CreateFileA(const char*, uint32_t, uint32_t, void*, uint32_t, uint32_t, void*);
int __stdcall WriteFile(void*, const void*, uint32_t, uint32_t*, void*);
void* __stdcall AddVectoredExceptionHandler(uint32_t, void*);
]])

local MARKER = "NOITA_NATIVE_CRASH_RECORDER"
local REGIONS_MARKER = "NOITA_NATIVE_CRASH_REGIONS" -- Where code installed later, like the profiler's, gets named
local THREAD_QUERY_LIMITED_INFORMATION = 0x0800
local DWORD_BYTES = 4
-- The installation block: handler code, one page of handler state, then the dump image and the live log
local HANDLER_CODE_BYTES = 0x2000
local HANDLER_STATE = HANDLER_CODE_BYTES
local DUMP_OFFSET = HANDLER_STATE + win32.PAGE_BYTES
local STATE_GUARD, STATE_SEQUENCE, STATE_WRITTEN, STATE_STACK_BYTES = 0x00, 0x04, 0x08, 0x0C
local STATE_DIGITS, STATE_RECORD = 0x10, 0x20
local STATE_EXIT_RECORD, STATE_EXIT_POINTERS, STATE_EXIT_CONTEXT = 0x100, 0x150, 0x160
local HEX_DIGITS = "0123456789abcdef"
-- CreateFileA: written through to disk, so the log can be read while the game runs
local GENERIC_WRITE, FILE_SHARE_READ, CREATE_NEW = 0x40000000, 1, 1
local FILE_FLAG_WRITE_THROUGH_AND_NORMAL = 0x80000080
local FIRST_HANDLER = 1 -- AddVectoredExceptionHandler: call this handler before the others
-- The record the exit hook hands the handler
local EXCEPTION_NONCONTINUABLE = 1
local EXIT_PARAMETER_COUNT = 1
local CONTEXT_CONTROL_AND_INTEGER = 0x10003 -- CONTEXT_i386 | CONTEXT_CONTROL | CONTEXT_INTEGER
-- Startup module snapshot
local MODULE_HANDLE_SLACK = 32 -- room for modules loaded between the two enumeration calls
local MODULE_PATH_CHARS = 1024
local UTF16_UNIT_BYTES = 2
local MODULE_INFO_BYTES = 12 -- MODULEINFO
local MODULE_INFO_BASE, MODULE_INFO_SIZE = 0, 1 -- dword indexes in it
local PE_HEADER_BYTES = 4096
local MODULE_LABEL_CHARS = 128
local HISTORY_HOOK_REGION = "Debug Helper Lua history hook"

---@class crash_recorder_module
local recorder = {}

---@class crash_recorder_loaded_module
---@field base number
---@field size integer
---@field name string UTF-16LE path
---@field label string ASCII module filename
---@field timestamp integer
---@field checksum integer

---@class crash_recorder_engine
---@field main_thread integer
---@field updated_entity number? address of the global GetUpdatedEntityID returns

---@class crash_recorder_installation
---@field block ffi.cdata*
---@field capacity integer
---@field process ffi.cdata*
---@field process_id integer
---@field modules crash_recorder_loaded_module[]
---@field output_stem string
---@field log ffi.cdata*?
---@field dump_file ffi.cdata*?
---@field history_module crash_recorder_history_module?
---@field history crash_recorder_history?
---@field image_base number
---@field timestamp integer
---@field symbols crash_recorder_symbols
---@field regions number? address of the named-region table the formatter checks outside modules
---@field engine crash_recorder_engine
---@field build string
---@field mods string[]

---Writes a dword at an address
---@param address number
---@param value number
local function poke_dword(address, value)
	ffi.cast("uint32_t*", address)[0] = value
end

---Uses a guarded read because the module list can change during the snapshot
---@param process ffi.cdata*
---@param module ffi.cdata*
---@param pe_header ffi.cdata*
---@param bytes_read ffi.cdata*
---@return integer timestamp
---@return integer checksum
local function read_pe_metadata(process, module, pe_header, bytes_read)
	if ffi.C.ReadProcessMemory(process, module, pe_header, ffi.sizeof(pe_header), bytes_read) == 0 then return 0, 0 end
	local nt_header = win32.read_dword(pe_header, win32.PE_NT_HEADER_POINTER)
	if nt_header + win32.PE_CHECKSUM + DWORD_BYTES >= bytes_read[0] or win32.read_dword(pe_header, nt_header) ~= win32.PE_SIGNATURE then
		return 0, 0
	end
	return win32.read_dword(pe_header, nt_header + win32.PE_TIMESTAMP), win32.read_dword(pe_header, nt_header + win32.PE_CHECKSUM)
end

---Handles of every loaded module
---@param process ffi.cdata*
---@return ffi.cdata* handles
---@return integer count
local function enumerate_modules(process)
	local handle_bytes = ffi.new("uint32_t[1]")
	assert(ffi.C.K32EnumProcessModules(process, nil, 0, handle_bytes) ~= 0, "K32EnumProcessModules failed")
	local handles = ffi.new("void*[?]", math.floor(handle_bytes[0] / DWORD_BYTES) + MODULE_HANDLE_SLACK)
	assert(
		ffi.C.K32EnumProcessModules(process, handles, ffi.sizeof(handles), handle_bytes) ~= 0 and handle_bytes[0] <= ffi.sizeof(handles),
		"Could not snapshot loaded modules"
	)
	return handles, math.floor(handle_bytes[0] / DWORD_BYTES)
end

---Snapshots module paths and PE metadata while the process is healthy
---@param process ffi.cdata*
---@return crash_recorder_loaded_module[]
local function snapshot_modules(process)
	local handles, count = enumerate_modules(process)
	local module_info, name = ffi.new("uint32_t[?]", MODULE_INFO_BYTES / DWORD_BYTES), ffi.new("uint16_t[?]", MODULE_PATH_CHARS)
	local pe_header, bytes_read = ffi.new("uint8_t[?]", PE_HEADER_BYTES), ffi.new("size_t[1]")
	local modules = {}
	for index = 0, count - 1 do
		local module = handles[index]
		local name_length = ffi.C.GetModuleFileNameW(module, name, MODULE_PATH_CHARS)
		if
			name_length > 0
			and name_length < MODULE_PATH_CHARS
			and ffi.C.K32GetModuleInformation(process, module, module_info, MODULE_INFO_BYTES) ~= 0
		then
			local timestamp, checksum = read_pe_metadata(process, module, pe_header, bytes_read)
			local path = ffi.string(name, name_length * UTF16_UNIT_BYTES)
			local label = path:gsub("%z", ""):match("[^\\/]+$")
			modules[#modules + 1] = {
				base = module_info[MODULE_INFO_BASE],
				size = module_info[MODULE_INFO_SIZE],
				name = path,
				label = label and label:sub(1, MODULE_LABEL_CHARS):gsub("[%c]", "?") or "module",
				timestamp = timestamp,
				checksum = checksum,
			}
		end
	end
	assert(#modules > 0, "No loaded module names")
	return modules
end

---Opens a write-through file that can be read during the run
---@param path string
---@return ffi.cdata*
local function open_output(path)
	local handle = ffi.C.CreateFileA(path, GENERIC_WRITE, FILE_SHARE_READ, nil, CREATE_NEW, FILE_FLAG_WRITE_THROUGH_AND_NORMAL, nil)
	assert(win32.address_of(handle) ~= win32.INVALID_HANDLE, "Cannot create " .. path .. " (Win32 " .. ffi.C.GetLastError() .. ")")
	return handle
end

---Writes the fixed header before the handler starts overwriting log slots
---@param log ffi.cdata*
---@param installation crash_recorder_installation
---@return integer header_bytes
local function write_log_header(log, installation)
	local header = (
		"Noita native crash recorder (Windows x86)\r\nPID %d, started %s\r\n"
		.. "Build %s, main image base 0x%08x, PE timestamp 0x%08x\r\n"
		.. "Active mods in load order: %s\r\n"
		.. "First-chance records include handled exceptions. Order by seq.\r\n"
		.. "The .dmp holds the latest fault, one thread, up to 16 KiB of stack, fault code bytes, and startup modules.\r\n"
		.. "The latest readable fault and available Lua calls appear below the raw records after a fault.\r\n"
	):format(
		installation.process_id,
		os.date("%Y-%m-%d %H:%M:%S"),
		installation.build,
		installation.image_base,
		installation.timestamp,
		#installation.mods > 0 and table.concat(installation.mods, ", ") or "unknown"
	)
	local blank_record = string.rep(" ", #observer.RECORD - #"\r\n") .. "\r\n"
	local initial = header .. blank_record:rep(observer.RECORD_COUNT)
	local written = ffi.new("uint32_t[1]")
	assert(ffi.C.WriteFile(log, initial, #initial, written, nil) ~= 0 and written[0] == #initial, "Could not write crash log header")
	return #header
end

---lua51.dll's import slot for exit, which LuaJIT calls after its panic handler and from os.exit
---@return number?
local function lua_exit_slot()
	local lua_library = ffi.C.GetModuleHandleA("lua51.dll")
	if lua_library == nil then return nil end
	for name, slot in pairs(win32.imports_of(lua_library, win32.address_of(lua_library))) do
		if name:match("!exit$") then return slot end
	end
end

---Fills what never changes in the exit hook's record: the code, one parameter (the exit status), the context
---flags (control and integer registers) and the two pointers the handler receives
---@param record number
---@param pointers number
---@param context number
local function prepare_exit_record(record, pointers, context)
	poke_dword(record + minidump.RECORD_CODE, minidump.LUA_EXIT)
	poke_dword(record + minidump.RECORD_FLAGS, EXCEPTION_NONCONTINUABLE)
	poke_dword(record + minidump.RECORD_PARAMETER_COUNT, EXIT_PARAMETER_COUNT)
	poke_dword(context + minidump.CONTEXT_FLAGS, CONTEXT_CONTROL_AND_INTEGER)
	poke_dword(pointers, record)
	poke_dword(pointers + DWORD_BYTES, context)
end

---Points an import slot at a hook, only if it still holds what the hook forwards to
---@param slot number
---@param expected number
---@param value number
---@return boolean
local function patch_slot(slot, expected, value)
	if ffi.cast("uint32_t*", slot)[0] ~= expected then return false end
	return win32.write_protected_dword(slot, value)
end

---Opens the log and the dump, writes the log's header and returns its size
---@param installation crash_recorder_installation
---@return integer header_bytes
local function open_outputs(installation)
	local log = open_output(installation.output_stem .. ".log")
	installation.log = log
	installation.dump_file = open_output(installation.output_stem .. ".dmp")
	return write_log_header(log, installation)
end

---Everything the generated handler needs to know at install
---@param installation crash_recorder_installation
---@param dump crash_recorder_dump
---@param summary crash_live_log_state
---@param header_bytes integer
---@param exit_original number?
---@return crash_recorder_observer_state
local function handler_state(installation, dump, summary, header_bytes, exit_original)
	local state_base = win32.address_of(installation.block) + HANDLER_STATE
	return {
		dump = dump,
		log = win32.address_of(installation.log),
		dump_handle = win32.address_of(installation.dump_file),
		header_bytes = header_bytes,
		guard = state_base + STATE_GUARD,
		sequence = state_base + STATE_SEQUENCE,
		written = state_base + STATE_WRITTEN,
		stack_bytes = state_base + STATE_STACK_BYTES,
		digits = state_base + STATE_DIGITS,
		text = state_base + STATE_RECORD,
		start_tick = ffi.C.GetTickCount(),
		start_unix = os.time(),
		history_snapshot = installation.history and installation.history.snapshot,
		summary = summary,
		exit_original = exit_original,
		exit_record = state_base + STATE_EXIT_RECORD,
		exit_context = state_base + STATE_EXIT_CONTEXT,
		exit_pointers = state_base + STATE_EXIT_POINTERS,
	}
end

---Lays out the dump in the block and checks that the live log fits after it
---@param installation crash_recorder_installation
---@return crash_recorder_dump
local function prepare_dump(installation)
	local dump = minidump.prepare(
		installation.block + DUMP_OFFSET,
		installation.modules,
		installation.process_id,
		installation.history_module,
		installation.history
	)
	assert(
		DUMP_OFFSET + dump.size + live_log.bytes(installation.history, installation.symbols, installation.modules) <= installation.capacity,
		"Crash buffers exceed reservation"
	)
	return dump
end

---Lays out the live log after the dump, then names the history hook's page
---@param installation crash_recorder_installation
---@param dump crash_recorder_dump
---@return crash_live_log_state
local function prepare_summary(installation, dump)
	local buffer = installation.block + DUMP_OFFSET + dump.size
	local summary = live_log.prepare(buffer, dump, installation.history, installation.modules, installation.symbols, installation.engine)
	installation.regions = summary.regions
	if installation.history then
		live_log.add_region(summary.regions, win32.address_of(installation.history.memory), win32.PAGE_BYTES, HISTORY_HOOK_REGION)
	end
	return summary
end

---Registers the handler only after its buffers, files and code are ready
---@param installation crash_recorder_installation
local function install_observer(installation)
	local block = installation.block
	local dump = prepare_dump(installation)
	local header_bytes = open_outputs(installation)
	local summary = prepare_summary(installation, dump)
	ffi.copy(block + HANDLER_STATE + STATE_DIGITS, HEX_DIGITS, #HEX_DIGITS)
	ffi.copy(block + HANDLER_STATE + STATE_RECORD, observer.RECORD, #observer.RECORD)
	local exit_slot = lua_exit_slot()
	local exit_original = exit_slot and ffi.cast("uint32_t*", exit_slot)[0]
	local state = handler_state(installation, dump, summary, header_bytes, exit_original)
	prepare_exit_record(state.exit_record, state.exit_pointers, state.exit_context)
	local entry, machine_code, exit_hook = observer.generate(win32.address_of(block), state)
	assert(#machine_code <= HANDLER_CODE_BYTES, "Observer code exceeds its reservation")
	ffi.copy(block, machine_code, #machine_code)
	assert(win32.make_executable(block, HANDLER_CODE_BYTES), "Could not make observer executable")
	assert(ffi.C.AddVectoredExceptionHandler(FIRST_HANDLER, ffi.cast("void*", entry)) ~= nil, "Could not register exception observer")
	if exit_slot and exit_original and exit_hook and not patch_slot(exit_slot, exit_original, exit_hook) then
		print("[crash recorder] Could not hook lua51.dll's exit; LuaJIT panics will not be recorded")
	end
end

---Finds exact function names and the updated-entity global in the running executable. A failed scan only
---leaves them out, since the heuristic names and the rest of the report do not depend on it.
---@param image_base number
---@return table<number, string> known_names
---@return number? updated_entity
---@return string build
local function scan_engine(image_base)
	local module = ffi.C.GetModuleHandleA(nil)
	local scanned, found = pcall(image_scanner.scan, module, image_base)
	if not scanned then return {}, nil, "?" end
	local image = win32.open_image(module, image_base)
	local names = {}
	for _, system in ipairs(found.systems) do
		names[win32.read_pointer(image, system.slot)] = system.name .. "::Update"
	end
	if found.update_slot and found.draw_slot then
		names[win32.read_pointer(image, found.update_slot)] = "DeathMatch::Update"
		names[win32.read_pointer(image, found.draw_slot)] = "DeathMatch::Draw"
	end
	return names, found.updated_entity, found.build
end

---The process's first thread, which runs WinMain, the game loop and the per-frame Lua callbacks. Mods load on
---another thread, so the thread installing the recorder is not it. Falls back to that thread.
---@return integer
local function initial_thread()
	local process = ffi.C.GetCurrentProcess()
	local next_handle = ffi.new("void*[1]")
	local created, exited, kernel, user = ffi.new("uint64_t[1]"), ffi.new("uint64_t[1]"), ffi.new("uint64_t[1]"), ffi.new("uint64_t[1]")
	local earliest, thread_id = math.huge, ffi.C.GetCurrentThreadId()
	local handle = nil
	while win32.ntdll.NtGetNextThread(process, handle, THREAD_QUERY_LIMITED_INFORMATION, 0, 0, next_handle) == 0 do
		if handle then ffi.C.CloseHandle(handle) end
		handle = next_handle[0]
		if ffi.C.GetThreadTimes(handle, created, exited, kernel, user) ~= 0 and (tonumber(created[0]) or math.huge) < earliest then
			earliest, thread_id = tonumber(created[0]) or math.huge, ffi.C.GetThreadId(handle)
		end
	end
	if handle then ffi.C.CloseHandle(handle) end
	return thread_id
end

---Names the main executable's functions and finds its PE timestamp. Indexing failures leave it unnamed.
---@param modules crash_recorder_loaded_module[]
---@param image_base number
---@param history crash_recorder_history?
---@param known_names table<number, string>
---@return integer timestamp
---@return crash_recorder_symbols
local function index_main_module(modules, image_base, history, known_names)
	for _, module in ipairs(modules) do
		if module.base == image_base then
			local described = { name = module.label, base = module.base, size = module.size, timestamp = module.timestamp }
			local indexed, found = pcall(symbols.index, described, history and history.name_map, known_names)
			return module.timestamp, indexed and found or symbols.empty()
		end
	end
	return 0, symbols.empty()
end

---Reserves the code and data pages together so they share a stable base
---@param process_id integer
---@param output_stem string
---@param history crash_recorder_history?
---@param mods string[]
---@return crash_recorder_installation
local function reserve_installation(process_id, output_stem, history, mods)
	local process = ffi.C.GetCurrentProcess()
	local modules = snapshot_modules(process)
	local image_base = win32.address_of(ffi.C.GetModuleHandleA(nil))
	local known_names, updated_entity, build = scan_engine(image_base)
	local timestamp, found = index_main_module(modules, image_base, history, known_names)
	local exported, exports = pcall(symbols.exports, modules, image_base)
	found.exports = exported and exports or {}
	local capacity = HANDLER_CODE_BYTES + win32.PAGE_BYTES + minidump.bytes(modules, history) + live_log.bytes(history, found, modules)
	local block = win32.allocate(capacity)
	assert(block, "VirtualAlloc failed")
	return {
		block = block,
		capacity = capacity,
		process = process,
		process_id = process_id,
		modules = modules,
		output_stem = output_stem,
		image_base = image_base,
		timestamp = timestamp,
		symbols = found,
		engine = { main_thread = initial_thread(), updated_entity = updated_entity },
		build = build,
		mods = mods,
	}
end

---Deletes earlier runs' files that never recorded a fault: an empty dump and a log without raw records.
---A game that is still running holds its files open, so deleting them fails and they stay.
local function remove_fault_free_runs()
	local found = ffi.new("crash_recorder_find_data[1]")
	local search = ffi.C.FindFirstFileA("crashes/noita-native-*.dmp", found)
	if win32.address_of(search) == win32.INVALID_HANDLE then return end
	repeat
		if found[0].size_high == 0 and found[0].size_low == 0 then
			local stem = "crashes/" .. ffi.string(found[0].name):gsub("%.dmp$", "")
			local log = io.open(stem .. ".log", "rb")
			local text = log and log:read("*a")
			if log then log:close() end
			local recorded = text and text:find(observer.RECORD_MARKER, 1, true)
			if not recorded and ffi.C.DeleteFileA(stem .. ".dmp") ~= 0 then ffi.C.DeleteFileA(stem .. ".log") end
		end
	until ffi.C.FindNextFileA(search, found) == 0
	ffi.C.FindClose(search)
end

---Prepares the optional history without making failure fatal for native capture
---@return crash_recorder_history_module module
---@return crash_recorder_history prepared
local function prepare_history()
	local history = dofile_once("mods/debug_helper/files/scripts/crash_recorder/history.lua") ---@type crash_recorder_history_module
	return history, history.prepare(ffi.C.GetModuleHandleA(nil))
end

---Loads the history when it is enabled, reporting instead of failing when it cannot be prepared
---@param enabled boolean?
---@return crash_recorder_history_module?
---@return crash_recorder_history?
local function optional_history(enabled)
	if not enabled then return nil, nil end
	local succeeded, module, prepared = pcall(prepare_history)
	if succeeded then return module, prepared end
	print("[crash recorder] Lua history unavailable: " .. tostring(module))
	return nil, nil
end

---Releases what a failed installation allocated and opened
---@param installation crash_recorder_installation?
---@param history crash_recorder_history?
local function release(installation, history)
	if installation then
		if installation.log then ffi.C.CloseHandle(installation.log) end
		if installation.dump_file then ffi.C.CloseHandle(installation.dump_file) end
		win32.free(installation.block)
	end
	if history then win32.free(history.memory) end
end

---Keeps one native observer alive across Lua state reloads
---@param history_enabled boolean?
---@param mods string[]? active mod IDs for the log header
---@return string output_stem
function recorder.install(history_enabled, mods)
	local existing_stem = win32.get_process_variable(MARKER)
	if existing_stem then return existing_stem end

	local process_id = ffi.C.GetCurrentProcessId()
	ffi.C.CreateDirectoryA("crashes", nil)
	pcall(remove_fault_free_runs)
	local output_stem = ("crashes/noita-native-%s-%d"):format(os.date("%Y%m%d-%H%M%S"), process_id)
	local history_module, history = optional_history(history_enabled)
	local reserved, installation = pcall(reserve_installation, process_id, output_stem, history, mods or {})
	if not reserved then
		release(nil, history)
		error(installation, 0)
	end
	installation.history_module, installation.history = history_module, history
	local succeeded, failure = pcall(install_observer, installation)
	if not succeeded then
		release(installation, history)
		error(failure, 0)
	end
	win32.set_process_variable(MARKER, output_stem)
	if installation.regions then win32.set_process_variable(REGIONS_MARKER, ("%x"):format(installation.regions)) end
	if history and history_module then
		local started, reason = pcall(history_module.start, history)
		if not started then print("[crash recorder] Lua history unavailable: " .. tostring(reason)) end
	end
	return output_stem
end

---Names code allocated outside any module after install, so crash frames inside it read as its name plus an
---offset. Does nothing when the recorder is not running in this process or its few slots are taken.
---@param start number
---@param size integer
---@param name string
function recorder.add_region(start, size, name)
	local value = win32.get_process_variable(REGIONS_MARKER)
	local table_address = value and tonumber(value, 16)
	if table_address then live_log.add_region(table_address, start, size, name) end
end

return recorder
