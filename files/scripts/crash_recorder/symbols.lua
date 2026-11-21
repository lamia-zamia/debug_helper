-- Names native code for the report while the game is healthy: functions and vtables from the running build's PE
-- file on disk, and the export tables of the loaded DLLs.
local bit = require("bit")
local ffi = require("ffi")
local win32 = dofile_once("mods/debug_helper/files/scripts/shared/win32.lua") ---@type win32_module

local DWORD_BYTES = 4
local WORD_BYTES = 2
local BYTE_VALUES = 256
local MAX_IMAGE_BYTES = 64 * 1024 * 1024
local MAX_SECTIONS = 96
local SECTION_NAME_BYTES = 8
local MAX_STRING_BYTES = 260
local FUNCTION_ALIGNMENT = 16
local MAX_RANGE_BYTES = 0x10000 -- how far past its entry a function's range reaches at most
local MAX_VIRTUAL_SLOTS = 64
local MAX_LITERAL_CHARS, ELLIPSIS = 60, "..."
local MIN_LITERAL_CHARS, MIN_LITERAL_LETTERS = 5, 4
-- DLLs have unexported functions between their exports. Past this distance from an export the code is more
-- likely one of those, so the address keeps only its module offset.
local EXPORT_REACH = 0x1000
-- The x86 the heuristics recognize
local PADDING, RET = 0xCC, 0xC3
local FRAME_PROLOGUE = "\x55\x8B\xEC" -- push ebp; mov ebp, esp
local PUSH_IMMEDIATE = "\x68"
local MOV_MEMORY_IMMEDIATE, LEA, ADD_IMMEDIATE8 = 0xC7, 0x8D, 0x83
local MODRM_EBP_DISPLACEMENT8, MODRM_EBP_DISPLACEMENT32 = 0x45, 0x85
local MODRM_ECX = 8 -- the register field of a ModRM byte naming ecx
local MOV_IMMEDIATE_FIXED_BYTES = 6 -- opcode, ModRM and the 32-bit immediate around the displacement
local PROFILE_SCOPE_REACH = 256 -- how far after a function's entry its profiling scope is looked for
local MODRM_DISPLACEMENT8_FIRST, MODRM_DISPLACEMENT8_LAST, MODRM_SIB = 0x40, 0x7F, 4
local MODRM_RM_VALUES = 8
local OPCODE_AND_MODRM_BYTES = 2
local MODRM_REGISTER_FIRST, MODRM_REGISTER_LAST = 0xC0, 0xC7
local FIELD_ADDRESS_LOOKBACK_FIRST, FIELD_ADDRESS_LOOKBACK_LAST = 16, 3 -- where before a push the field's address is taken
-- RTTI: a complete object locator's offset and type descriptor, and where a type descriptor keeps its name
local LOCATOR_OFFSET, LOCATOR_TYPE_DESCRIPTOR = 4, 12
local TYPE_DESCRIPTOR_NAME = 8
-- The export directory
local EXPORT_FUNCTION_COUNT, EXPORT_NAME_COUNT = 0x14, 0x18
local EXPORT_FUNCTIONS, EXPORT_NAMES, EXPORT_ORDINALS = 0x1C, 0x20, 0x24
local EXPORT_DIRECTORY_BYTES = 0x28
local MAX_EXPORTS = 0x10000

---@class crash_recorder_symbol_range
---@field start number
---@field limit number
---@field name string

---@class crash_recorder_vtable_range: crash_recorder_symbol_range
---@field object_offset integer where the vftable sits in the object: nonzero for a base class's

---@class crash_recorder_symbols
---@field functions crash_recorder_symbol_range[]
---@field vtables crash_recorder_vtable_range[]
---@field exports crash_recorder_symbol_range[]
---@field lua_script_offset integer? where LuaComponent keeps its script path

---@class crash_recorder_indexed_module
---@field name string the executable's file name in the game folder
---@field base number
---@field size integer
---@field timestamp integer

---@class crash_recorder_file_section
---@field relative_address integer
---@field offset integer in the file
---@field length integer
---@field code boolean
---@field name string

---@class crash_recorder_file_image
---@field data string
---@field base number the preferred image base its pointers assume
---@field sections crash_recorder_file_section[]

---@class crash_recorder_code_hit
---@field offset integer in the file
---@field text string

---@class crash_recorder_vtable_scan
---@field owners table<number, string|false> virtual function to its one owner, false when several claim it
---@field vtables crash_recorder_vtable_range[]
---@field types table<number, string|false> locator to class name

---@class crash_recorder_hit_cursor
---@field hits crash_recorder_code_hit[]
---@field index integer

---@class crash_recorder_section_namer
---@field image crash_recorder_file_image
---@field module crash_recorder_indexed_module
---@field api_names table<number, string>
---@field known_names table<number, string>
---@field virtual_owners table<number, string|false>
---@field sources crash_recorder_hit_cursor
---@field literals crash_recorder_hit_cursor
---@field pending number? the entry whose range is open
---@field pending_offset integer
---@field has_frame boolean

---@class crash_recorder_symbols_module
local symbols = {}

---Orders ranges by their start
---@param first crash_recorder_symbol_range
---@param second crash_recorder_symbol_range
---@return boolean
local function by_start(first, second)
	return first.start < second.start
end

---Reads an unsigned little-endian integer from a zero-based file offset
---@param data string
---@param offset integer
---@param size integer
---@return integer?
local function read_integer(data, offset, size)
	if offset < 0 or offset + size > #data then return nil end
	local value = 0
	for index = size - 1, 0, -1 do
		value = value * BYTE_VALUES + data:byte(offset + index + 1)
	end
	return value
end

---Reads an executable from the game folder, at most MAX_IMAGE_BYTES
---@param name string
---@return string?
local function read_file(name)
	if not name:lower():match("^[%w_.%-]+%.exe$") then return nil end
	local file = io.open(name, "rb")
	if not file then return nil end
	local size = file:seek("end")
	if not size or size > MAX_IMAGE_BYTES then
		file:close()
		return nil
	end
	file:seek("set")
	local data = file:read("*a")
	file:close()
	if not data or data:sub(1, 2) ~= "MZ" then return nil end
	return data
end

---Whether the file's headers are those of the loaded module: 32-bit x86 with its timestamp and size
---@param data string
---@param nt_header integer
---@param module crash_recorder_indexed_module
---@return boolean
local function matches_module(data, nt_header, module)
	return data:sub(nt_header + 1, nt_header + DWORD_BYTES) == "PE\0\0"
		and read_integer(data, nt_header + win32.PE_MACHINE, WORD_BYTES) == win32.PE_MACHINE_I386
		and read_integer(data, nt_header + win32.PE_OPTIONAL_HEADER, WORD_BYTES) == win32.PE_MAGIC_PE32
		and read_integer(data, nt_header + win32.PE_TIMESTAMP, DWORD_BYTES) == module.timestamp
		and read_integer(data, nt_header + win32.PE_IMAGE_SIZE, DWORD_BYTES) == module.size
end

---The file's sections that have bytes on disk
---@param data string
---@param first integer the first section header
---@param count integer
---@return crash_recorder_file_section[]
local function read_sections(data, first, count)
	local sections = {}
	for index = 0, count - 1 do
		local entry = first + index * win32.SECTION_HEADER_BYTES
		local offset = read_integer(data, entry + win32.SECTION_RAW_OFFSET, DWORD_BYTES) or 0
		local length = read_integer(data, entry + win32.SECTION_RAW_SIZE, DWORD_BYTES) or 0
		if length > 0 and offset + length <= #data then
			local characteristics = read_integer(data, entry + win32.SECTION_CHARACTERISTICS, DWORD_BYTES) or 0
			sections[#sections + 1] = {
				relative_address = read_integer(data, entry + win32.SECTION_RELATIVE_ADDRESS, DWORD_BYTES) or 0,
				offset = offset,
				length = length,
				code = bit.band(characteristics, win32.SECTION_IS_CODE) ~= 0,
				name = data:sub(entry + 1, entry + SECTION_NAME_BYTES):match("^[^%z]*"),
			}
		end
	end
	return sections
end

---Opens the matching x86 executable from the game directory
---@param module crash_recorder_indexed_module
---@return crash_recorder_file_image?
local function read_image(module)
	local data = read_file(module.name)
	if not data then return nil end
	local nt_header = read_integer(data, win32.PE_NT_HEADER_POINTER, DWORD_BYTES)
	if not nt_header or not matches_module(data, nt_header, module) then return nil end
	local preferred_base = read_integer(data, nt_header + win32.PE_IMAGE_BASE, DWORD_BYTES)
	local count = read_integer(data, nt_header + win32.PE_SECTION_COUNT, WORD_BYTES) or 0
	local optional_size = read_integer(data, nt_header + win32.PE_OPTIONAL_HEADER_SIZE, WORD_BYTES) or 0
	local first = nt_header + win32.PE_OPTIONAL_HEADER + optional_size
	if not preferred_base or count > MAX_SECTIONS or first + count * win32.SECTION_HEADER_BYTES > #data then return nil end
	return { data = data, base = preferred_base, sections = read_sections(data, first, count) }
end

---Translates a relative address to its bytes on disk
---@param image crash_recorder_file_image
---@param relative_address number
---@return integer? offset
---@return crash_recorder_file_section? section
local function locate(image, relative_address)
	for _, section in ipairs(image.sections) do
		local relative = relative_address - section.relative_address
		if relative >= 0 and relative < section.length then return section.offset + relative, section end
	end
end

---Reads a short NUL-terminated string addressed by the executable
---@param image crash_recorder_file_image
---@param address number
---@return string?
local function image_string(image, address)
	local offset, section = locate(image, address - image.base)
	if not offset or not section or section.code then return nil end
	local stop = image.data:find("\0", offset + 1, true)
	if not stop or stop - offset > MAX_STRING_BYTES or stop > section.offset + section.length then return nil end
	return image.data:sub(offset + 1, stop - 1)
end

---The label of a profiling scope constructed at offset: mov [ebp + d], label, then lea ecx, [ebp + d] before
---last_offset. The label reads "Class::Method".
---@param image crash_recorder_file_image
---@param offset integer
---@param last_offset integer
---@return string?
local function profile_label_at(image, offset, last_offset)
	local data = image.data
	local instruction, operand = data:byte(offset + 1, offset + 2)
	if instruction ~= MOV_MEMORY_IMMEDIATE or (operand ~= MODRM_EBP_DISPLACEMENT8 and operand ~= MODRM_EBP_DISPLACEMENT32) then return nil end
	local displacement_size = operand == MODRM_EBP_DISPLACEMENT8 and 1 or DWORD_BYTES
	local displacement = read_integer(data, offset + OPCODE_AND_MODRM_BYTES, displacement_size)
	local lea = offset + MOV_IMMEDIATE_FIXED_BYTES + displacement_size
	local opcode, destination = data:byte(lea + 1, lea + 2)
	if
		lea + 1 + displacement_size > last_offset
		or opcode ~= LEA
		or destination ~= operand + MODRM_ECX
		or read_integer(data, lea + OPCODE_AND_MODRM_BYTES, displacement_size) ~= displacement
	then
		return nil
	end
	local pointer = read_integer(data, offset + OPCODE_AND_MODRM_BYTES + displacement_size, DWORD_BYTES)
	local label = pointer and image_string(image, pointer)
	return label and label:match("^([%a_][%w_]*::[%a_][%w_]*)")
end

---Recognizes the constructor of a labeled native profiling scope near the entry
---@param image crash_recorder_file_image
---@param entry integer
---@param last_offset integer
---@return string?
local function profile_name(image, entry, last_offset)
	for offset = entry + #FRAME_PROLOGUE, math.min(entry + PROFILE_SCOPE_REACH, last_offset) do
		local name = profile_label_at(image, offset, last_offset)
		if name then return name end
	end
end

---Returns the class behind a complete object locator
---@param image crash_recorder_file_image
---@param locator_address number
---@return string?
local function vtable_type(image, locator_address)
	local locator, section = locate(image, locator_address - image.base)
	if not locator or not section or section.code or read_integer(image.data, locator, DWORD_BYTES) ~= 0 then return nil end
	local descriptor = read_integer(image.data, locator + LOCATOR_TYPE_DESCRIPTOR, DWORD_BYTES)
	local name = descriptor and image_string(image, descriptor + TYPE_DESCRIPTOR_NAME)
	return name and name:match("^%.%?A[VU]([%a_][%w_]*)@@$")
end

---A string that can name a function: printable, at least 5 characters of which 4 are letters, not an assertion's
---file path. Whitespace runs become one space so a label stays on one line.
---@param text string?
---@return string|false
local function as_label(text)
	if not text or #text < MIN_LITERAL_CHARS or text:find("[^\t\r\n\32-\126]") or text:find("[\\/]source[\\/]") then return false end
	if select(2, text:gsub("%a", "")) < MIN_LITERAL_LETTERS then return false end
	return (text:gsub("%s+", " "))
end

---The label a pushed string at this address makes, cached
---@param image crash_recorder_file_image
---@param address number
---@param cache table<number, string|false>
---@return string|false
local function literal_at(image, address, cache)
	local cached = cache[address]
	if cached ~= nil then return cached end
	local literal = as_label(image_string(image, address))
	cache[address] = literal
	return literal
end

---Every assertion file name in the data, by address, relative to the source folder
---@param image crash_recorder_file_image
---@return table<number, string>
local function index_source_paths(image)
	local data, paths = image.data, {}
	for _, section in ipairs(image.sections) do
		if not section.code then
			local position, limit = section.offset + 1, section.offset + section.length
			while true do
				local _, finish = data:find("%.cpp%z", position)
				if not finish or finish > limit then break end
				position = finish + 1
				local text = data:sub(math.max(section.offset + 1, finish - MAX_STRING_BYTES), finish - 1):match("[^%z]*$")
				local relative = text:match("[\\/]source[\\/](.*%.cpp)$")
				if relative then paths[image.base + section.relative_address + finish - 1 - #text - section.offset] = relative:gsub("\\", "/") end
			end
		end
	end
	return paths
end

---Each push of an assertion path in one code section, and separately each push of another string literal, by
---ascending offset
---@param image crash_recorder_file_image
---@param section crash_recorder_file_section
---@param paths table<number, string>
---@param cache table<number, string|false>
---@return crash_recorder_code_hit[] sources
---@return crash_recorder_code_hit[] literals
local function index_pushes(image, section, paths, cache)
	local data = image.data
	local sources, literals = {}, {}
	local position, limit = section.offset + 1, section.offset + section.length - DWORD_BYTES
	while true do
		local push = data:find(PUSH_IMMEDIATE, position, true)
		if not push or push > limit then break end
		position = push + 1
		local address = read_integer(data, push, DWORD_BYTES) or 0
		local source = paths[address]
		if source then
			sources[#sources + 1] = { offset = push - 1, text = source }
		else
			local literal = literal_at(image, address, cache)
			if literal then literals[#literals + 1] = { offset = push - 1, text = literal } end
		end
	end
	return sources, literals
end

---Offset of the field whose address is taken just before a push: lea r32, [r32 + d8] or add r32, d8
---@param data string
---@param push integer
---@return integer?
local function field_offset_before(data, push)
	local found
	for start = push - FIELD_ADDRESS_LOOKBACK_FIRST, push - FIELD_ADDRESS_LOOKBACK_LAST do
		local opcode, modrm, displacement = data:byte(start, start + 2)
		if opcode == LEA and modrm >= MODRM_DISPLACEMENT8_FIRST and modrm <= MODRM_DISPLACEMENT8_LAST and modrm % MODRM_RM_VALUES ~= MODRM_SIB then
			found = displacement
		end
		if opcode == ADD_IMMEDIATE8 and modrm >= MODRM_REGISTER_FIRST and modrm <= MODRM_REGISTER_LAST then found = displacement end
	end
	return found
end

---Address of the field name "script_source_file" in the executable's data
---@param image crash_recorder_file_image
---@return number?
local function script_field_name(image)
	-- find gives the 1-based index of the leading NUL, which is the 0-based file offset of the name itself
	local name = image.data:find("\0script_source_file\0", 1, true)
	if not name then return nil end
	for _, section in ipairs(image.sections) do
		if not section.code and name >= section.offset and name < section.offset + section.length then
			return image.base + section.relative_address + name - section.offset
		end
	end
end

---Offset of LuaComponent's script_source_file string, from the component's field visitor, which pushes the
---field name right after taking the field's address. The offset differs between builds (0x48 retail, 0x50 dev on
---Jan 25 2025), so it is read from the code. Nil unless every site agrees.
---@param image crash_recorder_file_image
---@return integer?
local function lua_script_offset(image)
	local address = script_field_name(image)
	if not address then return nil end
	local pattern = PUSH_IMMEDIATE .. win32.dword_string(address)
	local offset, position = nil, 1
	while true do
		local push = image.data:find(pattern, position, true)
		if not push then return offset end
		position = push + 1
		local found = field_offset_before(image.data, push)
		if found then
			if offset and offset ~= found then return nil end
			offset = found
		end
	end
end

---Whether a preferred-base address lies in one of the code sections
---@param image crash_recorder_file_image
---@param code_sections crash_recorder_file_section[]
---@param address number
---@return boolean
local function in_code(image, code_sections, address)
	local relative_address = address - image.base
	for _, section in ipairs(code_sections) do
		if relative_address >= section.relative_address and relative_address < section.relative_address + section.length then return true end
	end
	return false
end

---Adds the vftable that starts at offset, with where it sits in its objects
---@param scan crash_recorder_vtable_scan
---@param image crash_recorder_file_image
---@param start number its address in the running module
---@param owner string
---@param locator number
local function add_vtable(scan, image, start, owner, locator)
	local locator_offset = locate(image, locator - image.base)
	local object_offset = locator_offset and read_integer(image.data, locator_offset + LOCATOR_OFFSET, DWORD_BYTES) or 0
	scan.vtables[#scan.vtables + 1] = { start = start, limit = start + DWORD_BYTES, name = owner, object_offset = object_offset }
end

---Names a virtual function by its slot, unless another class claims it too
---@param scan crash_recorder_vtable_scan
---@param pointer number
---@param owner string
---@param slot integer
local function add_virtual_slot(scan, pointer, owner, slot)
	local name = ("%s virtual method +0x%X"):format(owner, slot * DWORD_BYTES)
	if scan.owners[pointer] == nil then
		scan.owners[pointer] = name
	elseif scan.owners[pointer] ~= name then
		scan.owners[pointer] = false
	end
end

---Walks one section's dwords: a pointer outside code that resolves to a class is a locator and starts a vftable,
---and the code pointers after it are that vftable's slots
---@param scan crash_recorder_vtable_scan
---@param image crash_recorder_file_image
---@param module_base number
---@param section crash_recorder_file_section
---@param code_sections crash_recorder_file_section[]
local function scan_vtable_section(scan, image, module_base, section, code_sections)
	local owner
	local locator, slot = 0, 0
	for offset = section.offset, section.offset + section.length - DWORD_BYTES, DWORD_BYTES do
		local pointer = read_integer(image.data, offset, DWORD_BYTES) or 0
		if not in_code(image, code_sections, pointer) then
			if scan.types[pointer] == nil then scan.types[pointer] = vtable_type(image, pointer) or false end
			owner, slot, locator = scan.types[pointer], 0, pointer
		elseif owner then
			if slot == 0 then add_vtable(scan, image, module_base + section.relative_address + offset - section.offset, owner, locator) end
			if slot < MAX_VIRTUAL_SLOTS then
				add_virtual_slot(scan, pointer, owner, slot)
				slot = slot + 1
			end
		end
	end
end

---Indexes RTTI vtables in one pass while the game is healthy. Also returns each vtable's address in the running
---module, for recognizing objects in memory.
---@param image crash_recorder_file_image
---@param module_base number
---@return table<number, string|false> owners
---@return crash_recorder_vtable_range[] vtables
local function index_virtual_owners(image, module_base)
	local scan = { owners = {}, vtables = {}, types = {} }
	local code_sections = {}
	for _, section in ipairs(image.sections) do
		if section.code then code_sections[#code_sections + 1] = section end
	end
	for _, section in ipairs(image.sections) do
		if section.name == ".rdata" then scan_vtable_section(scan, image, module_base, section, code_sections) end
	end
	return scan.owners, scan.vtables
end

---Moves the cursor to the first hit at or after an offset
---@param cursor crash_recorder_hit_cursor
---@param offset integer
local function skip_before(cursor, offset)
	while cursor.hits[cursor.index] and cursor.hits[cursor.index].offset < offset do
		cursor.index = cursor.index + 1
	end
end

---The one source file named between the pending entry and last_offset, if they all agree
---@param namer crash_recorder_section_namer
---@param last_offset integer
---@return string?
local function source_between(namer, last_offset)
	local cursor = namer.sources
	skip_before(cursor, namer.pending_offset)
	local source
	while cursor.hits[cursor.index] and cursor.hits[cursor.index].offset <= last_offset do
		local text = cursor.hits[cursor.index].text
		if source == nil then
			source = text
		elseif source ~= text then
			source = false
		end
		cursor.index = cursor.index + 1
	end
	return source and "in " .. source or nil
end

---The longest string the code between the pending entry and last_offset pushes, as a hint
---@param namer crash_recorder_section_namer
---@param last_offset integer
---@return string?
local function literal_between(namer, last_offset)
	local cursor = namer.literals
	skip_before(cursor, namer.pending_offset)
	local best
	while cursor.hits[cursor.index] and cursor.hits[cursor.index].offset <= last_offset do
		local text = cursor.hits[cursor.index].text
		if not best or #text > #best then best = text end
		cursor.index = cursor.index + 1
	end
	if not best then return nil end
	if #best > MAX_LITERAL_CHARS then best = best:sub(1, MAX_LITERAL_CHARS - #ELLIPSIS) .. ELLIPSIS end
	return ('uses "%s"'):format(best)
end

---Names the pending entry's range, which ends at the next entry so a short function cannot borrow its label
---@param namer crash_recorder_section_namer
---@param limit number the next entry's address
---@param last_offset integer the file offset before it
---@param functions crash_recorder_symbol_range[]
local function finish_range(namer, limit, last_offset, functions)
	local pending = namer.pending
	if not pending then return end
	local api_name = namer.api_names[pending]
	local name = namer.known_names[pending]
		or namer.has_frame and profile_name(namer.image, namer.pending_offset, last_offset)
		or namer.virtual_owners[namer.image.base + pending - namer.module.base]
		or (api_name and "Lua API " .. api_name)
		or source_between(namer, last_offset)
		or literal_between(namer, last_offset)
	if name then functions[#functions + 1] = { start = pending, limit = math.min(pending + MAX_RANGE_BYTES, limit), name = name } end
end

---Names each function in one code section. An entry is an aligned address after padding or a return.
---@param namer crash_recorder_section_namer
---@param section crash_recorder_file_section
---@param functions crash_recorder_symbol_range[]
local function index_section(namer, section, functions)
	local data, module_base = namer.image.data, namer.module.base
	for relative = -section.relative_address % FUNCTION_ALIGNMENT, section.length - #FRAME_PROLOGUE, FUNCTION_ALIGNMENT do
		local offset = section.offset + relative
		local preceding, first = data:byte(offset, offset + 1)
		if first ~= PADDING and (relative == 0 or preceding == PADDING or preceding == RET) then
			local address = module_base + section.relative_address + relative
			finish_range(namer, address, offset - 1, functions)
			namer.pending, namer.pending_offset = address, offset
			namer.has_frame = data:sub(offset + 1, offset + #FRAME_PROLOGUE) == FRAME_PROLOGUE
		end
	end
	finish_range(namer, module_base + section.relative_address + section.length, section.offset + section.length - 1, functions)
end

---Nothing named
---@return crash_recorder_symbols
function symbols.empty()
	return { functions = {}, vtables = {}, exports = {} }
end

---Discovers names from the running build's matching PE before installing the handler.
---known_names maps exact function addresses to names found by the image scanner, and wins over everything.
---api_names maps the addresses of Lua bindings to their names. Functions without a profiling label or
---vtable slot fall back to their binding name, then to the one source file their assertions mention, then
---to the longest string they push. Retail builds lack most assertion paths, so the last one names more there.
---@param module crash_recorder_indexed_module
---@param api_names table<number, string>?
---@param known_names table<number, string>?
---@return crash_recorder_symbols
function symbols.index(module, api_names, known_names)
	local image = read_image(module)
	if not image then return symbols.empty() end
	local virtual_owners, vtables = index_virtual_owners(image, module.base)
	local paths, cache = index_source_paths(image), {}
	local functions = {}
	for _, section in ipairs(image.sections) do
		if section.code then
			local sources, literals = index_pushes(image, section, paths, cache)
			index_section({
				image = image,
				module = module,
				api_names = api_names or {},
				known_names = known_names or {},
				virtual_owners = virtual_owners,
				sources = { hits = sources, index = 1 },
				literals = { hits = literals, index = 1 },
				pending_offset = 0,
				has_frame = false,
			}, section, functions)
		end
	end
	table.sort(functions, by_start)
	table.sort(vtables, by_start)
	return { functions = functions, vtables = vtables, exports = {}, lua_script_offset = lua_script_offset(image) }
end

---Named exports of one mapped module that point into its code, by address. Forwarders point into the export
---directory itself and are skipped. Aliases keep the first name.
---@param module crash_recorder_loaded_module
---@return table<number, string>
local function module_exports(module)
	local bytes = ffi.cast("uint8_t*", module.base)
	local read_dword = win32.read_dword
	local nt_header = read_dword(bytes, win32.PE_NT_HEADER_POINTER)
	local directory, directory_size =
		read_dword(bytes, nt_header + win32.PE_EXPORT_DIRECTORY), read_dword(bytes, nt_header + win32.PE_EXPORT_DIRECTORY_SIZE)
	local exports = {}
	if directory == 0 or directory + EXPORT_DIRECTORY_BYTES > module.size then return exports end
	local function_count, name_count = read_dword(bytes, directory + EXPORT_FUNCTION_COUNT), read_dword(bytes, directory + EXPORT_NAME_COUNT)
	local functions, names = read_dword(bytes, directory + EXPORT_FUNCTIONS), read_dword(bytes, directory + EXPORT_NAMES)
	local ordinals = read_dword(bytes, directory + EXPORT_ORDINALS)
	-- Every read below stays inside the mapped image: a stray read here would be a real access violation.
	if function_count > MAX_EXPORTS or name_count > MAX_EXPORTS then return exports end
	for _, table_end in ipairs({ functions + function_count * DWORD_BYTES, names + name_count * DWORD_BYTES, ordinals + name_count * WORD_BYTES }) do
		if table_end > module.size then return exports end
	end
	local image = win32.open_image(bytes, module.base)
	local ordinal_table = ffi.cast("uint16_t*", bytes + ordinals)
	for index = 0, name_count - 1 do
		local ordinal = ordinal_table[index]
		local target = ordinal < function_count and read_dword(bytes, functions + ordinal * DWORD_BYTES) or 0
		local address = module.base + target
		local name = read_dword(bytes, names + index * DWORD_BYTES)
		local forwarded = target >= directory and target < directory + directory_size
		if target ~= 0 and not forwarded and name < module.size and not exports[address] and win32.is_code(image, address) then
			exports[address] = ffi.string(bytes + name)
		end
	end
	return exports
end

---Appends one module's export ranges. A range ends at the next export, at EXPORT_REACH or at its code section's
---end, whichever comes first.
---@param ranges crash_recorder_symbol_range[]
---@param module crash_recorder_loaded_module
local function add_export_ranges(ranges, module)
	local exports = module_exports(module)
	local starts = {}
	for address in pairs(exports) do
		starts[#starts + 1] = address
	end
	table.sort(starts)
	local image = win32.open_image(ffi.cast("uint8_t*", module.base), module.base)
	for index, start in ipairs(starts) do
		local limit = math.min(starts[index + 1] or math.huge, start + EXPORT_REACH)
		for _, section in ipairs(image.code_sections) do
			local section_start = module.base + section.relative_address
			if start >= section_start and start < section_start + section.size then limit = math.min(limit, section_start + section.size) end
		end
		ranges[#ranges + 1] = { start = start, limit = limit, name = exports[start] }
	end
end

---Ranges in every module but the main one, each named by the export it starts at. A module whose export table
---cannot be read is left to its module offsets.
---@param modules crash_recorder_loaded_module[]
---@param main_base number
---@return crash_recorder_symbol_range[]
function symbols.exports(modules, main_base)
	local ranges = {}
	for _, module in ipairs(modules) do
		if module.base ~= main_base then pcall(add_export_ranges, ranges, module) end
	end
	table.sort(ranges, by_start)
	return ranges
end

---Each startup module's address range, named by its file name
---@param modules crash_recorder_loaded_module[]
---@return crash_recorder_symbol_range[]
function symbols.module_ranges(modules)
	local ranges = {}
	for _, module in ipairs(modules) do
		ranges[#ranges + 1] = { start = module.base, limit = module.base + module.size, name = module.label }
	end
	table.sort(ranges, by_start)
	return ranges
end

return symbols
