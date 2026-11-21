-- The minidump the native handler fills in. Its layout is fixed at install, so at a fault the handler only copies
-- values into place and writes the file. The offsets below are the ones the handler and its report read.
local ffi = require("ffi")
local bit = require("bit")
local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module

ffi.cdef([[
void __stdcall GetSystemInfo(void*);
int32_t __stdcall RtlGetVersion(void*);
]])

local DWORD_BYTES = 4
local SIGNATURE = 0x504D444D -- "MDMP"
local FORMAT_VERSION = 0xA793
local HEADER_BYTES = 32
local HEADER_VERSION, HEADER_STREAM_COUNT, HEADER_DIRECTORY = 4, 8, 12
local DIRECTORY_ENTRY_BYTES = 12
local ENTRY_TYPE, ENTRY_SIZE, ENTRY_OFFSET = 0, 4, 8
local THREAD_LIST_STREAM, MODULE_LIST_STREAM, MEMORY_LIST_STREAM = 3, 4, 5
local EXCEPTION_STREAM, SYSTEM_INFO_STREAM, MISC_INFO_STREAM = 6, 7, 15
local BASE_STREAM_COUNT = 6
local SYSTEM_INFO_BYTES, THREAD_LIST_BYTES, MEMORY_LIST_BYTES, EXCEPTION_STREAM_BYTES, MISC_INFO_BYTES = 56, 52, 36, 168, 24
local LIST_COUNT_BYTES = 4 -- every list stream starts with its count
local FIXED_BYTES = 0x1000 -- header, directory, the fixed-size streams and the context
local MODULE_BYTES = 108
local MODULE_BASE, MODULE_SIZE, MODULE_CHECKSUM, MODULE_TIMESTAMP, MODULE_NAME = 0, 8, 12, 16, 20
local NAME_TERMINATOR_BYTES = 2 -- the UTF-16 NUL after a module path
local MODULE_RESERVE_BYTES = MODULE_BYTES + 8 -- the entry, its path's length and NUL, and alignment
local SERVICE_PACK_BYTES = 8 -- an empty MINIDUMP_STRING
local MISC_SIZE, MISC_FLAGS, MISC_PROCESS_ID = 0, 4, 8
local MISC_PROCESS_ID_VALID = 1
-- MINIDUMP_SYSTEM_INFO, filled from GetSystemInfo and RtlGetVersion
local SYSTEM_PROCESSOR, SYSTEM_REVISION, SYSTEM_MAJOR, SYSTEM_MINOR = 0, 4, 8, 12
local SYSTEM_BUILD, SYSTEM_PLATFORM, SYSTEM_SERVICE_PACK = 16, 20, 24
local OS_VERSION_INFO_BYTES = 276 -- RTL_OSVERSIONINFOW
local OS_MAJOR, OS_MINOR, OS_BUILD = 1, 2, 3 -- dword indexes in it
local SYSTEM_INFO_DWORDS = 9 -- the part of SYSTEM_INFO read here
local PROCESSOR_COUNT, PROCESSOR_LEVEL_AND_REVISION = 5, 8 -- dword indexes in it
local MAX_REPORTED_PROCESSORS = 255
local PRODUCT_WORKSTATION = 0x01000000 -- VER_NT_WORKSTATION in the ProductType byte
local PLATFORM_WIN32_NT = 2
local HALF_DWORD_BITS, LOW_HALF = 16, 0xFFFF

---@class crash_recorder_context_register
---@field name string
---@field offset integer in the x86 CONTEXT
---@field operand x86_operand

---@class crash_recorder_minidump_module
local minidump = {
	CONTEXT_BYTES = 716, -- an x86 CONTEXT, extended registers included
	STACK_BYTES = 16 * 1024, -- the most of the fault thread's stack the dump keeps
	CODE_BYTES = 256, -- code around the faulting instruction
	HEADER_TIME = 20,
	-- Exception codes the handler and report test for. LUA_EXIT is not from Windows: the exit hook reports
	-- LuaJIT's exit (after its panic, or os.exit) under it.
	ACCESS_VIOLATION = 0xC0000005,
	IN_PAGE_ERROR = 0xC0000006,
	LUA_EXIT = 0xE04C4A58,
	ACCESS_PARAMETER_COUNT = 2, -- an access violation's operation, then its address
	-- x86 CONTEXT
	CONTEXT_FLAGS = 0x00,
	CONTEXT_EDI = 0x9C,
	CONTEXT_ESI = 0xA0,
	CONTEXT_EBX = 0xA4,
	CONTEXT_EDX = 0xA8,
	CONTEXT_ECX = 0xAC,
	CONTEXT_EAX = 0xB0,
	CONTEXT_EBP = 0xB4,
	CONTEXT_EIP = 0xB8,
	CONTEXT_ESP = 0xC4,
	-- EXCEPTION_RECORD, as Windows hands it to the handler
	RECORD_CODE = 0,
	RECORD_FLAGS = 4,
	RECORD_ADDRESS = 12,
	RECORD_PARAMETER_COUNT = 16,
	RECORD_PARAMETERS = 20,
	-- MINIDUMP_THREAD, from crash_recorder_dump.thread
	THREAD_ID = 0,
	THREAD_TEB = 16,
	THREAD_STACK_START = 24,
	THREAD_STACK_SIZE = 32,
	THREAD_STACK_RVA = 36,
	THREAD_CONTEXT_SIZE = 40,
	THREAD_CONTEXT_RVA = 44,
	-- MINIDUMP_EXCEPTION_STREAM, from crash_recorder_dump.exception
	EXCEPTION_THREAD_ID = 0,
	EXCEPTION_CODE = 8,
	EXCEPTION_FLAGS = 12,
	EXCEPTION_ADDRESS = 24,
	EXCEPTION_PARAMETER_COUNT = 32,
	EXCEPTION_PARAMETERS = 40,
	EXCEPTION_PARAMETER_BYTES = 8,
	MAX_EXCEPTION_PARAMETERS = 15,
	EXCEPTION_CONTEXT_SIZE = 160,
	EXCEPTION_CONTEXT_RVA = 164,
	-- MINIDUMP_MEMORY_LIST, from crash_recorder_dump.memory: a count, then 16-byte descriptors
	MEMORY_DESCRIPTORS = 4,
	MEMORY_DESCRIPTOR_SHIFT = 4,
	DESCRIPTOR_START = 0,
	DESCRIPTOR_SIZE = 8,
	DESCRIPTOR_RVA = 12,
}

---The general registers in the order the report prints them
---@type crash_recorder_context_register[]
minidump.CONTEXT_REGISTERS = {
	{ name = "EAX", offset = minidump.CONTEXT_EAX, operand = x86.eax },
	{ name = "ECX", offset = minidump.CONTEXT_ECX, operand = x86.ecx },
	{ name = "EDX", offset = minidump.CONTEXT_EDX, operand = x86.edx },
	{ name = "EBX", offset = minidump.CONTEXT_EBX, operand = x86.ebx },
	{ name = "ESI", offset = minidump.CONTEXT_ESI, operand = x86.esi },
	{ name = "EDI", offset = minidump.CONTEXT_EDI, operand = x86.edi },
	{ name = "EBP", offset = minidump.CONTEXT_EBP, operand = x86.ebp },
	{ name = "ESP", offset = minidump.CONTEXT_ESP, operand = x86.esp },
}

---@class crash_recorder_dump
---@field base number
---@field size integer
---@field time number
---@field thread number the MINIDUMP_THREAD
---@field exception number the MINIDUMP_EXCEPTION_STREAM
---@field context number
---@field memory number the MINIDUMP_MEMORY_LIST
---@field memory_size number its size field in the stream directory
---@field stack number
---@field code number
---@field history number?

---@class crash_recorder_dump_writer
---@field buffer ffi.cdata*
---@field cursor integer
---@field stream_index integer

---Writes a dword at a file-relative offset
---@param writer crash_recorder_dump_writer
---@param offset integer
---@param value number
local function write_dword(writer, offset, value)
	ffi.cast("uint32_t*", writer.buffer + offset)[0] = value
end

---Reserves space on a four-byte boundary
---@param writer crash_recorder_dump_writer
---@param size integer
---@return integer offset
local function reserve(writer, size)
	local offset = writer.cursor
	writer.cursor = writer.cursor + size + (DWORD_BYTES - size % DWORD_BYTES) % DWORD_BYTES
	return offset
end

---Adds a directory entry and returns the offsets its writer needs
---@param writer crash_recorder_dump_writer
---@param kind integer
---@param size integer
---@return integer stream_offset
---@return integer size_field_offset
local function add_stream(writer, kind, size)
	local entry = HEADER_BYTES + writer.stream_index * DIRECTORY_ENTRY_BYTES
	local offset = reserve(writer, size)
	write_dword(writer, entry + ENTRY_TYPE, kind)
	write_dword(writer, entry + ENTRY_SIZE, size)
	write_dword(writer, entry + ENTRY_OFFSET, offset)
	writer.stream_index = writer.stream_index + 1
	return offset, entry + ENTRY_SIZE
end

---Writes the signature and the directory's place
---@param writer crash_recorder_dump_writer
---@param stream_count integer
local function write_header(writer, stream_count)
	write_dword(writer, 0, SIGNATURE)
	write_dword(writer, HEADER_VERSION, FORMAT_VERSION)
	write_dword(writer, HEADER_STREAM_COUNT, stream_count)
	write_dword(writer, HEADER_DIRECTORY, HEADER_BYTES)
end

---Queries Windows now, since the handler cannot fill the system-info stream itself
---@param writer crash_recorder_dump_writer
---@param system integer
---@param service_pack integer
local function write_system_info(writer, system, service_pack)
	local version = ffi.new("uint32_t[?]", OS_VERSION_INFO_BYTES / DWORD_BYTES, { OS_VERSION_INFO_BYTES })
	local processor = ffi.new("uint32_t[?]", SYSTEM_INFO_DWORDS)
	win32.ntdll.RtlGetVersion(version)
	ffi.C.GetSystemInfo(processor)
	local level_and_revision = processor[PROCESSOR_LEVEL_AND_REVISION]
	local processor_count = math.min(processor[PROCESSOR_COUNT], MAX_REPORTED_PROCESSORS)
	-- The architecture field stays 0, x86
	write_dword(writer, system + SYSTEM_PROCESSOR, bit.lshift(bit.band(level_and_revision, LOW_HALF), HALF_DWORD_BITS))
	write_dword(
		writer,
		system + SYSTEM_REVISION,
		bit.bor(bit.rshift(level_and_revision, HALF_DWORD_BITS), bit.lshift(processor_count, HALF_DWORD_BITS), PRODUCT_WORKSTATION)
	)
	write_dword(writer, system + SYSTEM_MAJOR, version[OS_MAJOR])
	write_dword(writer, system + SYSTEM_MINOR, version[OS_MINOR])
	write_dword(writer, system + SYSTEM_BUILD, version[OS_BUILD])
	write_dword(writer, system + SYSTEM_PLATFORM, PLATFORM_WIN32_NT)
	write_dword(writer, system + SYSTEM_SERVICE_PACK, service_pack)
end

---Writes the startup module list with file-relative pointers to the paths
---@param writer crash_recorder_dump_writer
---@param module_list integer
---@param modules crash_recorder_loaded_module[]
local function write_module_list(writer, module_list, modules)
	write_dword(writer, module_list, #modules)
	for index, module in ipairs(modules) do
		local entry = module_list + LIST_COUNT_BYTES + (index - 1) * MODULE_BYTES
		local name = reserve(writer, DWORD_BYTES + #module.name + NAME_TERMINATOR_BYTES)
		write_dword(writer, name, #module.name)
		ffi.copy(writer.buffer + name + DWORD_BYTES, module.name, #module.name)
		write_dword(writer, entry + MODULE_BASE, module.base)
		write_dword(writer, entry + MODULE_SIZE, module.size)
		write_dword(writer, entry + MODULE_CHECKSUM, module.checksum)
		write_dword(writer, entry + MODULE_TIMESTAMP, module.timestamp)
		write_dword(writer, entry + MODULE_NAME, name)
	end
end

---Points the thread and the exception at the one context the handler saves
---@param writer crash_recorder_dump_writer
---@param thread integer
---@param exception integer
---@param context integer
local function write_context_locations(writer, thread, exception, context)
	write_dword(writer, thread + minidump.THREAD_CONTEXT_SIZE, minidump.CONTEXT_BYTES)
	write_dword(writer, thread + minidump.THREAD_CONTEXT_RVA, context)
	write_dword(writer, exception + minidump.EXCEPTION_CONTEXT_SIZE, minidump.CONTEXT_BYTES)
	write_dword(writer, exception + minidump.EXCEPTION_CONTEXT_RVA, context)
end

---Upper bound of the dump's size
---@param modules crash_recorder_loaded_module[]
---@param history crash_recorder_history?
---@return integer
function minidump.bytes(modules, history)
	local bytes = FIXED_BYTES + minidump.STACK_BYTES + minidump.CODE_BYTES + (history and history.size or 0)
	for _, module in ipairs(modules) do
		bytes = bytes + MODULE_RESERVE_BYTES + #module.name
	end
	return bytes
end

---Builds the layout before any exception can reach the handler
---@param buffer ffi.cdata*
---@param modules crash_recorder_loaded_module[]
---@param process_id integer
---@param history_module crash_recorder_history_module?
---@param history crash_recorder_history?
---@return crash_recorder_dump
function minidump.prepare(buffer, modules, process_id, history_module, history)
	local stream_count = BASE_STREAM_COUNT + (history and 1 or 0)
	local writer = { buffer = buffer, cursor = HEADER_BYTES + stream_count * DIRECTORY_ENTRY_BYTES, stream_index = 0 }
	write_header(writer, stream_count)
	local system = add_stream(writer, SYSTEM_INFO_STREAM, SYSTEM_INFO_BYTES)
	local thread_list = add_stream(writer, THREAD_LIST_STREAM, THREAD_LIST_BYTES)
	local module_list = add_stream(writer, MODULE_LIST_STREAM, LIST_COUNT_BYTES + #modules * MODULE_BYTES)
	local memory, memory_size = add_stream(writer, MEMORY_LIST_STREAM, MEMORY_LIST_BYTES)
	local exception = add_stream(writer, EXCEPTION_STREAM, EXCEPTION_STREAM_BYTES)
	local misc = add_stream(writer, MISC_INFO_STREAM, MISC_INFO_BYTES)
	local history_offset
	if history and history_module then
		history_offset = add_stream(writer, history_module.STREAM_TYPE, history.size)
		history_module.prepare_stream(buffer + history_offset, history)
	end
	local context = reserve(writer, minidump.CONTEXT_BYTES)
	local service_pack = reserve(writer, SERVICE_PACK_BYTES)
	write_system_info(writer, system, service_pack)
	write_dword(writer, misc + MISC_SIZE, MISC_INFO_BYTES)
	write_dword(writer, misc + MISC_FLAGS, MISC_PROCESS_ID_VALID)
	write_dword(writer, misc + MISC_PROCESS_ID, process_id)
	write_dword(writer, thread_list, 1)
	local thread = thread_list + LIST_COUNT_BYTES
	write_context_locations(writer, thread, exception, context)
	write_module_list(writer, module_list, modules)

	local stack = reserve(writer, minidump.STACK_BYTES)
	local code = reserve(writer, minidump.CODE_BYTES)
	write_dword(writer, thread + minidump.THREAD_STACK_RVA, stack)
	local base = win32.address_of(buffer)
	return {
		base = base,
		size = writer.cursor,
		time = base + minidump.HEADER_TIME,
		thread = base + thread,
		exception = base + exception,
		context = base + context,
		memory = base + memory,
		memory_size = base + memory_size,
		stack = base + stack,
		code = base + code,
		history = history_offset and base + history_offset,
	}
end

return minidump
