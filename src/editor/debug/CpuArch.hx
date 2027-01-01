package editor.debug;

import runtime.ProcessDebug;

/**
 * What the debugger needs to know of the processor of the program it debugs: x86 (32 and 64-bit) or 64-bit ARM. Code is read and
 * written one trap at a time: a byte on x86, a 4-byte instruction on ARM64.
 *
 * `runtime.ProcessDebug` gives both the same stops: after a breakpoint the instruction pointer is past the trap, a watched
 * address is reported once the access is done, and bit 8 of the flags register asks for a single step.
 */
enum abstract CpuArch(Int) {
	var X86 = 0;
	var Arm64 = 1;

	/** The processor of this machine, which a process it debugs runs on. **/
	public static function host():CpuArch
		return ProcessDebug.isArm64() ? Arm64 : X86;

	/** The size of a breakpoint's instruction. **/
	public var trapSize(get, never):Int;

	/** A breakpoint's instruction: `int3`, or `brk #0`. **/
	public var trap(get, never):Int;

	/** How many general registers there are, numbered from 0; on ARM64, the stack pointer comes after them. **/
	public var registerCount(get, never):Int;

	function get_trapSize():Int
		return this == 1 ? 4 : 1;

	function get_trap():Int
		return this == 1 ? 0xD4200000 : 0xCC;

	function get_registerCount():Int
		return this == 1 ? 31 : 16;

	/**
	 * A return address as the code it names. ARM64 signs the ones C code saves where the processor has pointer authentication,
	 * in the bits above a user address.
	 */
	public function codeAddress(address:Pointer):Pointer
		return this == 1 ? Pointer.make(address.i64.low, address.i64.high & 0xFFFF) : address;

	/**
	 * Whether a thread stopped before the ARM64 instruction `instruction` has its caller's frame pointer, its return address being
	 * in x30: at a `ret`, before a function's frame record is stored (`stp x29, x30, [sp, #-16]!`) or made the frame pointer
	 * (`mov x29, sp`), and on the `nop` a patchable function starts with, before its first opcode (`beforeOpcodes`).
	 */
	public static function isArm64Frameless(instruction:Int, beforeOpcodes:Bool):Bool
		return instruction == 0xD65F03C0 || instruction == 0xA9BF7BFD || instruction == 0x910003FD
			|| (beforeOpcodes && instruction == 0xD503201F);

	/** Whether the ARM64 instruction `instruction` is `ret`. **/
	public static function isArm64Return(instruction:Int):Bool
		return instruction == 0xD65F03C0;

	/**
	 * The processor's number of the register the JIT numbers `register`: ARM64's x5 is numbered 32 there, as 5 names the frame
	 * pointer on every processor.
	 */
	public function jitRegister(register:Int):Int
		return this == 1 && register == 32 ? 5 : register;

	public function registerName(register:Int):String {
		if (this == 1)
			return register == 31 ? "sp" : "x" + register;
		return [
			"rax",
			"rcx",
			"rdx",
			"rbx",
			"rsp",
			"rbp",
			"rsi",
			"rdi",
			"r8",
			"r9",
			"r10",
			"r11",
			"r12",
			"r13",
			"r14",
			"r15"
		][register];
	}

	public function floatRegisterName(register:Int):String
		return (this == 1 ? "d" : "xmm") + register;

	/** The name of the frame pointer. **/
	public var framePointerName(get, never):String;

	function get_framePointerName():String
		return this == 1 ? "x29" : "rbp";
}
