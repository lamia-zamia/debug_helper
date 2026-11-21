-- The formats the Lua call history shares between its parts: the snapshot the hook writes, the dump keeps and the
-- report reads, and the filter tables Lua fills and the hook probes. The offline decoder in the decompile project's
-- tests reads the snapshot through these struct names too.
local ffi = require("ffi")
local bit = require("bit")
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module

local CAPACITY = 2048
local KEY_TIERS = 2 -- Removals, then creations and changes.
local KEY_CAPACITY = 256
local KEY_CALLERS = 3
local KEY_TEXT_BYTES = 60
local SOURCE_BYTES = 92
local ARGUMENT_COUNT = 2
local FILTER_SLOTS = 256
local HASH_SHIFT_LOW, HASH_SHIFT_HIGH = 4, 13
local DWORD_BYTES = 4

ffi.cdef(([[
typedef struct {
	uint32_t target, tick, thread_id;
	int32_t line;
	double arguments[%d];
	uint32_t numeric;
	char source[%d];
} crash_history_entry;
typedef struct {
	int32_t line;
	char source[%d];
} crash_history_frame;
typedef struct {
	crash_history_entry call;
	uint32_t repeats;
	char text[%d];
	crash_history_frame callers[%d];
} crash_history_key_entry;
typedef struct {
	uint32_t version, sequence, tick, status;
	crash_history_entry entries[%d];
	uint32_t key_sequence[%d];
	crash_history_key_entry key_entries[%d][%d];
} crash_history_snapshot;
]]):format(ARGUMENT_COUNT, SOURCE_BYTES, SOURCE_BYTES, KEY_TEXT_BYTES, KEY_CALLERS, CAPACITY, KEY_TIERS, KEY_TIERS, KEY_CAPACITY))

---@class crash_history_snapshot
---@field version integer
---@field sequence integer
---@field tick integer
---@field status integer

---Byte offset of a field in one of the structs above
---@param struct_name string
---@param field string
---@return integer
local function offset_of(struct_name, field)
	return (assert(ffi.offsetof(struct_name, field)))
end

---Size of one of the structs above
---@param struct_name string
---@return integer
local function size_of(struct_name)
	return (assert(ffi.sizeof(struct_name)))
end

---@class crash_recorder_history_layout_module
local history_layout = {
	CAPACITY = CAPACITY,
	KEY_TIERS = KEY_TIERS,
	KEY_CAPACITY = KEY_CAPACITY,
	KEY_CALLERS = KEY_CALLERS,
	KEY_TEXT_BYTES = KEY_TEXT_BYTES,
	SOURCE_BYTES = SOURCE_BYTES,
	ARGUMENT_COUNT = ARGUMENT_COUNT,
	ARGUMENT_BYTES = 8,
	STATUS_RECORDING = 1,
	STATUS_BUSY = 2, -- a call was being recorded when the snapshot was taken
	FIRST_NUMERIC = 1, -- presence bits in an entry's numeric field
	SECOND_NUMERIC = 2,
	ENTRY_BYTES = size_of("crash_history_entry"),
	ENTRY_TARGET = offset_of("crash_history_entry", "target"),
	ENTRY_TICK = offset_of("crash_history_entry", "tick"),
	ENTRY_THREAD = offset_of("crash_history_entry", "thread_id"),
	ENTRY_LINE = offset_of("crash_history_entry", "line"),
	ENTRY_ARGUMENTS = offset_of("crash_history_entry", "arguments"),
	ENTRY_NUMERIC = offset_of("crash_history_entry", "numeric"),
	ENTRY_SOURCE = offset_of("crash_history_entry", "source"),
	FRAME_BYTES = size_of("crash_history_frame"),
	FRAME_LINE = offset_of("crash_history_frame", "line"),
	FRAME_SOURCE = offset_of("crash_history_frame", "source"),
	KEY_ENTRY_BYTES = size_of("crash_history_key_entry"),
	KEY_REPEATS = offset_of("crash_history_key_entry", "repeats"),
	KEY_TEXT = offset_of("crash_history_key_entry", "text"),
	KEY_CALLER_FRAMES = offset_of("crash_history_key_entry", "callers"),
	SNAPSHOT_BYTES = size_of("crash_history_snapshot"),
	SNAPSHOT_SEQUENCE = offset_of("crash_history_snapshot", "sequence"),
	SNAPSHOT_TICK = offset_of("crash_history_snapshot", "tick"),
	SNAPSHOT_STATUS = offset_of("crash_history_snapshot", "status"),
	SNAPSHOT_ENTRIES = offset_of("crash_history_snapshot", "entries"),
	SNAPSHOT_KEY_SEQUENCES = offset_of("crash_history_snapshot", "key_sequence"),
	SNAPSHOT_KEY_ENTRIES = offset_of("crash_history_snapshot", "key_entries"),
	-- A filter table: open-addressed slots of binding addresses, then a value for each slot
	FILTER_SLOTS = FILTER_SLOTS,
	FILTER_VALUES = FILTER_SLOTS * DWORD_BYTES,
}

---The slot a binding's address probes first, as the hook computes it
---@param pointer number
---@return integer
function history_layout.filter_slot(pointer)
	return bit.band(bit.bxor(bit.rshift(pointer, HASH_SHIFT_LOW), bit.rshift(pointer, HASH_SHIFT_HIGH)), FILTER_SLOTS - 1)
end

---Mixes an address in EAX into a table index in ECX. The filter tables use HASH_SHIFT_HIGH; the state cache mixes
---in higher bits.
---@param assembler x86_assembler
---@param high_shift integer?
function history_layout.emit_address_hash(assembler, high_shift)
	assembler:mov(x86.ecx, x86.eax)
	assembler:mov(x86.edx, x86.eax)
	assembler:shr(x86.ecx, HASH_SHIFT_LOW)
	assembler:shr(x86.edx, high_shift or HASH_SHIFT_HIGH)
	assembler:xor(x86.ecx, x86.edx)
end

---Starts a probe: points EDX at filter slot ECX, wrapping around the table
---@param assembler x86_assembler
---@param table_address number
function history_layout.emit_filter_slot(assembler, table_address)
	assembler:label("probe")
	assembler:and_(x86.ecx, FILTER_SLOTS - 1)
	assembler:imul(x86.edx, x86.ecx, DWORD_BYTES)
	assembler:add(x86.edx, table_address)
end

return history_layout
