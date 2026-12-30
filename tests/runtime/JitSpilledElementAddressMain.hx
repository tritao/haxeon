import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlFunction.HlInstruction;
import compiler.backend.hl.HlType;
import compiler.backend.hl.HlWriter;
import platform.HostFiles;
import std.process.Environment;

/**
 * Emits element addresses whose base, index and result all live in the frame, for elements of 1, 2, 4 and 8 bytes. The
 * x86-64 JIT has one temporary for the three, and once loaded the index over the base. tests/programs/jit-spilled-address.hx
 * meets that in Haxeon code, which scales its indices itself; `RefOffset` leaves the scaling to the JIT. The module compares
 * each address with the one the runtime computes, and exits with the element's size when they differ.
 */
class JitSpilledElementAddressMain {
	static inline final INT = 1;
	static inline final BYTES = 2;
	static inline final SIZES = 4;
	static inline final FIRST_REFERENCE = 6;
	static inline final FIRST_ADDRESS_TYPE = 14;

	/** Function indices: three natives, the empty function, one address function for each size, and the entry point. */
	static inline final EXIT = 0;

	static inline final ALLOCATE = 1;
	static inline final OFFSET = 2;
	static inline final EMPTY = 3;
	static inline final FIRST_ADDRESS = 4;
	static inline final ENTRY = 8;

	/**
	 * The address of element `index` (argument 7) of `base` (argument 6), or null if a value held across the call changed. The
	 * base and the index are past the register arguments. The first arguments and their sums hold every register that
	 * survives a call, so the address, which lives across one, is in the frame too.
	 */
	static function address(size:Int):HlFunction {
		var registers = [for (_ in 0...6) INT];
		registers.push(FIRST_REFERENCE + size);
		registers.push(INT);
		// 8-10: sums; 11: the address; 12: void; 13: the total; 14: its expected value; 15: the result.
		for (type in [INT, INT, INT, FIRST_REFERENCE + size, 0, INT, INT, BYTES])
			registers.push(type);
		var code = [Add(8, 0, 1), Add(9, 1, 2), Add(10, 2, 3), RefOffset(11, 6, 7), Call0(12, EMPTY), LoadInt(13, 0)];
		for (_ in 0...2)
			for (value in [0, 1, 2, 3, 4, 8, 9, 10])
				code.push(Add(13, 13, value));
		for (instruction in [
			LoadInt(14, 1),
			JumpEqual(13, 14, 0),
			LoadNull(15),
			Return(15),
			Label(0),
			UnsafeCast(15, 11),
			Return(15)
		])
			code.push(instruction);
		return new HlFunction(FIRST_ADDRESS_TYPE + size, FIRST_ADDRESS + size, registers, code);
	}

	static function entry():HlFunction {
		// 0: an Int; 1: the memory; 2: void; 3-8: the values to hold; 9: the index; 10: the byte offset; 11, 12: addresses.
		var registers = [INT, BYTES, 0, INT, INT, INT, INT, INT, INT, INT, INT, BYTES, BYTES];
		var code = [LoadInt(0, 2), Call1(1, ALLOCATE, 0), LoadInt(9, 7)];
		for (value in 0...6)
			code.push(LoadInt(3 + value, 3));
		for (size in 0...SIZES) {
			registers.push(FIRST_REFERENCE + size);
			var base = 13 + size;
			code.push(UnsafeCast(base, 1));
			code.push(CallN(11, FIRST_ADDRESS + size, [3, 4, 5, 6, 7, 8, base, 9]));
			code.push(LoadInt(0, 3 + size));
			code.push(Mul(10, 9, 0));
			code.push(Call2(12, OFFSET, 1, 10));
			code.push(JumpEqual(11, 12, size));
			code.push(Call1(2, EXIT, 0));
			code.push(Label(size));
		}
		code.push(LoadInt(0, 8));
		code.push(Call1(2, EXIT, 0));
		code.push(Return(2));
		return new HlFunction(10, ENTRY, registers, code);
	}

	static function main():Void {
		var code = new HlCode();
		code.types = [
			Simple(HlType.Void),
			Simple(HlType.I32),
			Simple(HlType.Bytes),
			Simple(HlType.Ui8),
			Simple(HlType.Ui16),
			Simple(HlType.I64),
			Parameterized(HlType.Ref, 3),
			Parameterized(HlType.Ref, 4),
			Parameterized(HlType.Ref, INT),
			Parameterized(HlType.Ref, 5),
			Function([], 0),
			Function([INT], 0),
			Function([INT], BYTES),
			Function([BYTES, INT], BYTES)
		];
		for (size in 0...SIZES)
			code.types.push(Function([INT, INT, INT, INT, INT, INT, FIRST_REFERENCE + size, INT], BYTES));
		// Every held value is 1, so the five and their three sums of two total 11, twice.
		code.ints = [0, 22, 256, 1, 2, 4, 8, 5, 42];
		code.strings = ["std", "sys_exit", "alloc_bytes", "bytes_offset"];
		code.natives = [
			{library: 0, name: 1, type: 11, functionIndex: EXIT},
			{library: 0, name: 2, type: 12, functionIndex: ALLOCATE},
			{library: 0, name: 3, type: 13, functionIndex: OFFSET}
		];
		code.functions = [new HlFunction(10, EMPTY, [0], [Return(0)])];
		for (size in 0...SIZES)
			code.functions.push(address(size));
		code.functions.push(entry());
		code.entryPoint = ENTRY;
		HostFiles.writeBytes(Environment.arguments()[0], HlWriter.encode(code));
	}
}
