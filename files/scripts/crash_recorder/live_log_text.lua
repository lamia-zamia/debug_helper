-- Text primitives the native report is built from: copying strings, numbers in decimal and hex, and the writer
-- shorthands every section uses. All of it runs in the handler, so none of it calls Lua or the CRT.
local x86 = dofile_once("mods/debug_helper/files/scripts/shared/x86_assembler.lua") ---@type x86_assembler_module

local eax, ecx, edx = x86.eax, x86.ecx, x86.edx
local esi, edi, esp = x86.esi, x86.edi, x86.esp
local at = x86.at

local DECIMAL_BASE = 10
local HEX_DIGIT_COUNT = 8
local NIBBLE_BITS = 4
local TOP_NIBBLE_SHIFT = 28
local FIRST_PRINTABLE, DELETE = 32, 127
-- A double as two dwords: the high one holds the sign, the exponent and the top 20 bits of the fraction
local DOUBLE_HIGH = 4
local DOUBLE_SIGN_BYTE, SIGN_BIT = 7, 0x80
local DOUBLE_SIGN_CLEAR = 0x7FFFFFFF
local DOUBLE_HIGH_FRACTION = 0xFFFFF
local DOUBLE_IMPLICIT_ONE = 0x100000
local LARGEST_INTEGER_EXPONENT = 31 -- above it the value needs more than 32 bits
local DOUBLE_FRACTION_BITS = 52
local DWORD_BITS = 32

---@class crash_live_log_writers
---@field text fun(address: number) appends a literal
---@field character fun(character: string) appends one ASCII character
---@field decimal fun(operand: x86_operand|number) appends an unsigned value in decimal
---@field hex fun(operand: x86_operand|number) appends "0x" and eight hex digits

---@class crash_live_log_context
---@field assembler x86_assembler
---@field dump crash_recorder_dump
---@field state crash_live_log_state
---@field literals crash_live_log_literals
---@field write crash_live_log_writers
---@field copy number routine: copies the string at ESI to EDI, leaving EDI at its NUL
---@field decimal number routine: appends EAX in decimal
---@field hex number routine: writes ECX as eight hex digits at EDI
---@field read_memory number ReadProcessMemory

---@class crash_live_log_text_module
local live_log_text = {
	HEX_DIGIT_COUNT = HEX_DIGIT_COUNT,
	DOUBLE_EXPONENT_SHIFT = 20, -- where the exponent starts in the high dword
	DOUBLE_EXPONENT_BIAS = 1023,
	DWORD_BITS = DWORD_BITS,
}

---Copies a NUL-terminated string from ESI, leaving EDI at the NUL
---@param assembler x86_assembler
---@return number entry_address
function live_log_text.emit_copy(assembler)
	local entry = assembler:begin_routine()
	assembler:label("next_byte")
	assembler:lodsb()
	assembler:test(x86.al, x86.al)
	assembler:je("copied")
	assembler:stosb()
	assembler:jmp("next_byte")
	assembler:label("copied")
	assembler:ret()
	return entry
end

---Copies at most byte_limit - 1 bytes from ESI, replacing control characters so a user-supplied chunk name stays
---on one log line
---@param assembler x86_assembler
---@param byte_limit integer
---@return number entry_address
function live_log_text.emit_source(assembler, byte_limit)
	local entry = assembler:begin_routine()
	assembler:mov(ecx, byte_limit - 1)
	assembler:label("next_byte")
	assembler:lodsb()
	assembler:test(x86.al, x86.al)
	assembler:je("copied")
	assembler:cmp(x86.al, FIRST_PRINTABLE)
	assembler:jb("control")
	assembler:cmp(x86.al, DELETE)
	assembler:jne("copy_byte")
	assembler:label("control")
	assembler:mov(x86.al, string.byte("?"))
	assembler:label("copy_byte")
	assembler:stosb()
	assembler:dec(ecx)
	assembler:jne("next_byte")
	assembler:label("copied")
	assembler:ret()
	return entry
end

---Appends an unsigned decimal value from EAX
---@param assembler x86_assembler
---@return number entry_address
function live_log_text.emit_decimal(assembler)
	local entry = assembler:begin_routine()
	assembler:push(esi)
	assembler:mov(esi, 0)
	assembler:mov(ecx, DECIMAL_BASE)
	assembler:label("divide")
	assembler:xor(edx, edx)
	assembler:div(ecx)
	assembler:add(edx, string.byte("0"))
	assembler:push(edx)
	assembler:inc(esi)
	assembler:test(eax, eax)
	assembler:jne("divide")
	assembler:label("print_digit")
	assembler:pop(eax)
	assembler:stosb()
	assembler:dec(esi)
	assembler:jne("print_digit")
	assembler:pop(esi)
	assembler:ret()
	return entry
end

---Appends ECX in hex without leading zeros, as debuggers print symbol offsets
---@param context crash_live_log_context
---@return number entry_address
function live_log_text.emit_short_hex(context)
	local assembler = context.assembler
	local entry = assembler:begin_routine()
	assembler:mov(esi, context.literals.hex)
	assembler:call(context.copy)
	assembler:mov(edx, HEX_DIGIT_COUNT)
	assembler:label("skip")
	assembler:cmp(edx, 1)
	assembler:je("digit")
	assembler:mov(eax, ecx)
	assembler:shr(eax, TOP_NIBBLE_SHIFT)
	assembler:test(eax, eax)
	assembler:jne("digit")
	assembler:shl(ecx, NIBBLE_BITS)
	assembler:dec(edx)
	assembler:jmp("skip")
	live_log_text.emit_hex_digits(assembler, context.literals.hex_digits)
	assembler:ret()
	return entry
end

---Writes the top EDX nibbles of ECX at EDI as hex digits, looked up in the 16-character table at digits. Places
---the label "digit" where the loop starts.
---@param assembler x86_assembler
---@param digits number
function live_log_text.emit_hex_digits(assembler, digits)
	assembler:label("digit")
	assembler:mov(eax, ecx)
	assembler:shr(eax, TOP_NIBBLE_SHIFT)
	assembler:add(eax, digits)
	assembler:mov(x86.al, x86.byte_at(eax))
	assembler:stosb()
	assembler:shl(ecx, NIBBLE_BITS)
	assembler:dec(edx)
	assembler:jne("digit")
end

---The writer shorthands, bound to the routines they call
---@param assembler x86_assembler
---@param copy number
---@param decimal number
---@param hex number
---@param hex_prefix number the "0x" literal
---@return crash_live_log_writers
function live_log_text.new_writers(assembler, copy, decimal, hex, hex_prefix)
	return {
		text = function(address)
			assembler:mov(esi, address)
			assembler:call(copy)
		end,
		character = function(character)
			assembler:mov(x86.byte_at(edi), string.byte(character))
			assembler:inc(edi)
		end,
		decimal = function(operand)
			assembler:mov(eax, operand)
			assembler:call(decimal)
		end,
		hex = function(operand)
			assembler:mov(esi, hex_prefix)
			assembler:call(copy)
			assembler:mov(ecx, operand)
			assembler:call(hex)
		end,
	}
end

---Checks that the double's magnitude in EAX (high) and EDX (low) is a whole number below 2^32, leaving it in EAX.
---Shifts the 53-bit significand right by 52 minus the exponent and back, so any lost bit shows as a mismatch.
---@param assembler x86_assembler
local function emit_integer_magnitude(assembler)
	assembler:and_(eax, DOUBLE_HIGH_FRACTION)
	assembler:add(eax, DOUBLE_IMPLICIT_ONE)
	assembler:not_(ecx)
	assembler:add(ecx, DOUBLE_FRACTION_BITS + 1)
	assembler:cmp(ecx, DWORD_BITS)
	assembler:jb("shift_pair")
	assembler:test(edx, edx)
	assembler:jne("floating")
	assembler:mov(edx, eax)
	assembler:sub(ecx, DWORD_BITS)
	assembler:shr(edx, x86.cl)
	assembler:shl(edx, x86.cl)
	assembler:cmp(eax, edx)
	assembler:jne("floating")
	assembler:shr(eax, x86.cl)
	assembler:jmp("sign")
	assembler:label("shift_pair")
	assembler:push(edx)
	assembler:shr(edx, x86.cl)
	assembler:shl(edx, x86.cl)
	assembler:cmp(edx, at(esp))
	assembler:pop(edx)
	assembler:jne("floating")
	assembler:shrd_cl(edx, eax)
	assembler:mov(eax, edx)
end

---Prints exact signed or unsigned 32-bit integers from the saved double at ESI. The dump keeps the other values.
---@param context crash_live_log_context
---@return number entry_address
function live_log_text.emit_number(context)
	local assembler, write = context.assembler, context.write
	local entry = assembler:begin_routine()
	assembler:mov(eax, at(esi, DOUBLE_HIGH))
	assembler:and_(eax, DOUBLE_SIGN_CLEAR)
	assembler:mov(edx, at(esi))
	assembler:mov(ecx, eax)
	assembler:shr(ecx, live_log_text.DOUBLE_EXPONENT_SHIFT)
	assembler:sub(ecx, live_log_text.DOUBLE_EXPONENT_BIAS)
	assembler:cmp(ecx, LARGEST_INTEGER_EXPONENT)
	assembler:jbe("integer_exponent")
	assembler:or_(eax, edx) -- zero is the one value below an exponent of 0 that prints
	assembler:jne("floating")
	assembler:call(context.decimal)
	assembler:ret()
	assembler:label("integer_exponent")
	emit_integer_magnitude(assembler)
	assembler:label("sign")
	assembler:test(x86.byte_at(esi, DOUBLE_SIGN_BYTE), SIGN_BIT)
	assembler:je("magnitude")
	write.character("-")
	assembler:label("magnitude")
	assembler:call(context.decimal)
	assembler:ret()
	assembler:label("floating")
	write.text(context.literals.floating)
	assembler:ret()
	return entry
end

return live_log_text
