local ffi = require("ffi")
local bit = require("bit")

ffi.cdef([[
void* GetModuleHandleA(const char* name);
void* GetProcAddress(void* module, const char* name);
void* VirtualAlloc(void* address, size_t size, uint32_t type, uint32_t protect);
int VirtualFree(void* address, size_t size, uint32_t type);
int VirtualProtect(void* address, size_t size, uint32_t protect, uint32_t* old);
int FlushInstructionCache(void* process, const void* address, size_t size);
int QueryPerformanceCounter(int64_t* out);
int QueryPerformanceFrequency(int64_t* out);
uint32_t GetCurrentThreadId(void);
uint32_t GetCurrentProcessId(void);
int K32GetProcessMemoryInfo(void* process, uint32_t* counters, uint32_t size);
void* GetCurrentProcess(void);
int NtGetNextThread(void* process, void* thread, uint32_t access, uint32_t attributes, uint32_t flags, void** next);
uint32_t GetThreadId(void* thread);
int GetThreadTimes(void* thread, uint64_t* created, uint64_t* exited, uint64_t* kernel, uint64_t* user);
int CloseHandle(void* handle);
uint32_t GetEnvironmentVariableA(const char* name, char* out, uint32_t size);
int SetEnvironmentVariableA(const char* name, const char* value);
void* CreateThread(void* attributes, size_t stack, void* start, void* parameter, uint32_t flags, uint32_t* id);
int CreateDirectoryA(const char* path, void* attributes);
int IsBadReadPtr(const void* address, size_t size);
]])

local DWORD_BYTES = 4
local BYTE_VALUES = 256
local PROCESS_VARIABLE_BYTES = 1024
local IMPORT_DESCRIPTOR_BYTES = 20
local IMPORT_NAME_TABLE, IMPORT_DLL_NAME, IMPORT_ADDRESS_TABLE = 0, 12, 16
local IMPORT_BY_ORDINAL = 0x80000000
local IMPORT_NAME_HINT_BYTES = 2

---@class win32_image_section
---@field relative_address integer
---@field size integer rounded down to whole dwords

---@class win32_loaded_image
---@field bytes ffi.cdata*
---@field dwords ffi.cdata*
---@field image_base number the base its stored pointers are relative to
---@field data_sections win32_image_section[]
---@field code_sections win32_image_section[]

---@class win32_module
local win32 = {
	PAGE_BYTES = 0x1000,
	PAGE_READWRITE = 0x04,
	PAGE_EXECUTE_READ = 0x20,
	PAGE_EXECUTE_READWRITE = 0x40,
	MEM_COMMIT_AND_RESERVE = 0x3000,
	MEM_RELEASE = 0x8000,
	INVALID_HANDLE = 0xFFFFFFFF,
	CURRENT_PROCESS = -1, -- the pseudo-handle GetCurrentProcess returns, as machine code pushes it
	-- Thread environment block fields, read through fs: on x86
	TEB_STACK_BASE = 0x04,
	TEB_STACK_LIMIT = 0x08,
	TEB_SELF = 0x18,
	TEB_THREAD_ID = 0x24,
	TEB_LAST_ERROR = 0x34,
	-- Offsets in a 32-bit PE image. Those after NT_HEADER_POINTER count from the NT header it points to.
	PE_NT_HEADER_POINTER = 0x3C,
	PE_SIGNATURE = 0x4550, -- "PE\0\0"
	PE_MACHINE = 4,
	PE_MACHINE_I386 = 0x14C,
	PE_SECTION_COUNT = 6,
	PE_TIMESTAMP = 8,
	PE_OPTIONAL_HEADER_SIZE = 20,
	PE_OPTIONAL_HEADER = 24,
	PE_MAGIC_PE32 = 0x10B, -- the optional header's first field
	PE_IMAGE_BASE = 0x34,
	PE_IMAGE_SIZE = 0x50,
	PE_CHECKSUM = 0x58,
	PE_EXPORT_DIRECTORY = 0x78,
	PE_EXPORT_DIRECTORY_SIZE = 0x7C,
	PE_IMPORT_DIRECTORY = 0x80,
	-- Section headers, which follow the optional header
	SECTION_HEADER_BYTES = 40,
	SECTION_VIRTUAL_SIZE = 8,
	SECTION_RELATIVE_ADDRESS = 12,
	SECTION_RAW_SIZE = 16,
	SECTION_RAW_OFFSET = 20,
	SECTION_CHARACTERISTICS = 36,
	SECTION_IS_CODE = 0x20000000,
}

win32.ntdll = ffi.load("ntdll")

---Pointer as a Lua number
---@param pointer ffi.cdata*
---@return number
function win32.address_of(pointer)
	return tonumber(ffi.cast("uintptr_t", pointer)) or 0
end

---32 bits at a byte offset
---@param bytes ffi.cdata*
---@param offset integer
---@return integer
function win32.read_dword(bytes, offset)
	return ffi.cast("uint32_t*", bytes + offset)[0]
end

---A dword as the four little-endian bytes memory holds it in
---@param value number
---@return string
function win32.dword_string(value)
	local bytes = {}
	for index = 1, DWORD_BYTES do
		bytes[index] = string.char(value % BYTE_VALUES)
		value = math.floor(value / BYTE_VALUES)
	end
	return table.concat(bytes)
end

---Views memory as one C struct
---@generic Struct
---@param struct_name `Struct`
---@param address ffi.cdata*|number
---@return Struct
function win32.struct_at(struct_name, address)
	return ffi.cast(struct_name .. "*", address)
end

---Views memory as an array of C structs, indexed from 0
---@generic Struct
---@param struct_name `Struct`
---@param address ffi.cdata*|number
---@return Struct[]
function win32.array_at(struct_name, address)
	return ffi.cast(struct_name .. "*", address)
end

---Allocates a zeroed array of C structs, indexed from 0
---@generic Struct
---@param struct_name `Struct`
---@param count integer
---@return Struct[]
function win32.new_array(struct_name, count)
	return ffi.new(struct_name .. "[?]", count)
end

---Import slots of a loaded module, as "dll!name" to slot address
---@param module ffi.cdata* the module, laid out as loaded
---@param image_base number
---@return table<string, number>
function win32.imports_of(module, image_base)
	local read_dword = win32.read_dword
	local bytes = ffi.cast("uint8_t*", module)
	local imports = {}
	local descriptor = read_dword(bytes, read_dword(bytes, win32.PE_NT_HEADER_POINTER) + win32.PE_IMPORT_DIRECTORY)
	while read_dword(bytes, descriptor + IMPORT_DLL_NAME) ~= 0 do
		local dll = ffi.string(bytes + read_dword(bytes, descriptor + IMPORT_DLL_NAME)):lower()
		local name_table, address_table = read_dword(bytes, descriptor + IMPORT_NAME_TABLE), read_dword(bytes, descriptor + IMPORT_ADDRESS_TABLE)
		local names = name_table ~= 0 and name_table or address_table
		local index = 0
		while read_dword(bytes, names + index * DWORD_BYTES) ~= 0 do
			local name_entry = read_dword(bytes, names + index * DWORD_BYTES)
			if name_entry < IMPORT_BY_ORDINAL then
				imports[dll .. "!" .. ffi.string(bytes + name_entry + IMPORT_NAME_HINT_BYTES)] = image_base + address_table + index * DWORD_BYTES
			end
			index = index + 1
		end
		descriptor = descriptor + IMPORT_DESCRIPTOR_BYTES
	end
	return imports
end

---Reads the section table
---@param module ffi.cdata* the module, laid out as loaded
---@param image_base number
---@return win32_loaded_image
function win32.open_image(module, image_base)
	local read_dword = win32.read_dword
	local bytes = ffi.cast("uint8_t*", module)
	local nt_header = read_dword(bytes, win32.PE_NT_HEADER_POINTER)
	local section_count = ffi.cast("uint16_t*", bytes + nt_header + win32.PE_SECTION_COUNT)[0]
	local optional_header_size = ffi.cast("uint16_t*", bytes + nt_header + win32.PE_OPTIONAL_HEADER_SIZE)[0]
	local image = {
		bytes = bytes,
		dwords = ffi.cast("uint32_t*", module),
		image_base = image_base,
		data_sections = {},
		code_sections = {},
	}
	for index = 0, section_count - 1 do
		local header = nt_header + win32.PE_OPTIONAL_HEADER + optional_header_size + index * win32.SECTION_HEADER_BYTES
		local virtual_size = read_dword(bytes, header + win32.SECTION_VIRTUAL_SIZE)
		local section = {
			relative_address = read_dword(bytes, header + win32.SECTION_RELATIVE_ADDRESS),
			size = virtual_size - virtual_size % DWORD_BYTES,
		}
		local is_code = bit.band(read_dword(bytes, header + win32.SECTION_CHARACTERISTICS), win32.SECTION_IS_CODE) ~= 0
		local list = is_code and image.code_sections or image.data_sections
		list[#list + 1] = section
	end
	return image
end

---Whether an address lies in an executable section
---@param image win32_loaded_image
---@param address number
---@return boolean
function win32.is_code(image, address)
	local relative_address = address - image.image_base
	for _, section in ipairs(image.code_sections) do
		if relative_address >= section.relative_address and relative_address < section.relative_address + section.size then return true end
	end
	return false
end

---Reads a stored pointer through its address
---@param image win32_loaded_image
---@param address number
---@return integer
function win32.read_pointer(image, address)
	return win32.read_dword(image.bytes, address - image.image_base)
end

---Address of an export of a loaded module, nil when either is missing
---@param module_name string
---@param procedure_name string
---@return number?
function win32.procedure_address(module_name, procedure_name)
	local module = ffi.C.GetModuleHandleA(module_name)
	if module == nil then return nil end
	local address = win32.address_of(ffi.C.GetProcAddress(module, procedure_name))
	return address ~= 0 and address or nil
end

---Commits read-write memory
---@param size integer
---@return ffi.cdata*? bytes nil when Windows refuses
function win32.allocate(size)
	local memory = ffi.C.VirtualAlloc(nil, size, win32.MEM_COMMIT_AND_RESERVE, win32.PAGE_READWRITE)
	if memory == nil then return nil end
	return ffi.cast("uint8_t*", memory)
end

---Releases memory from win32.allocate
---@param memory ffi.cdata*
function win32.free(memory)
	ffi.C.VirtualFree(memory, 0, win32.MEM_RELEASE)
end

---Turns freshly written machine code read-only and executable
---@param memory ffi.cdata*
---@param size integer
---@return boolean
function win32.make_executable(memory, size)
	local old_protection = ffi.new("uint32_t[1]")
	return ffi.C.VirtualProtect(memory, size, win32.PAGE_EXECUTE_READ, old_protection) ~= 0
		and ffi.C.FlushInstructionCache(ffi.C.GetCurrentProcess(), memory, size) ~= 0
end

---Overwrites a dword in memory that may be read-only, such as an import or vftable slot
---@param address number
---@param value number
---@return boolean written
function win32.write_protected_dword(address, value)
	local pointer = ffi.cast("void*", address)
	local old_protection = ffi.new("uint32_t[1]")
	if ffi.C.VirtualProtect(pointer, DWORD_BYTES, win32.PAGE_EXECUTE_READWRITE, old_protection) == 0 then return false end
	ffi.cast("uint32_t*", address)[0] = value
	ffi.C.VirtualProtect(pointer, DWORD_BYTES, old_protection[0], old_protection)
	return true
end

---Leaves a value for later Lua states of this process. A child process inherits the variable, so the value is
---tagged with this process's id.
---@param name string
---@param value string
function win32.set_process_variable(name, value)
	ffi.C.SetEnvironmentVariableA(name, ffi.C.GetCurrentProcessId() .. ":" .. value)
end

---Reads a value win32.set_process_variable left in this process, ignoring one inherited from another
---@param name string
---@return string?
function win32.get_process_variable(name)
	local buffer = ffi.new("char[?]", PROCESS_VARIABLE_BYTES)
	local length = ffi.C.GetEnvironmentVariableA(name, buffer, PROCESS_VARIABLE_BYTES)
	if length == 0 or length >= PROCESS_VARIABLE_BYTES then return nil end
	local process_id, value = ffi.string(buffer, length):match("^(%d+):(.*)$")
	if tonumber(process_id) ~= ffi.C.GetCurrentProcessId() then return nil end
	return value
end

return win32
