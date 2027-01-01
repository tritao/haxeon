import editor.debug.CpuArch;
import editor.debug.Eval;
import editor.debug.Pointer;

/**
 * What the debugger knows of each processor it debugs, x86 and 64-bit ARM, whichever this machine is: its trap, how its
 * code and return addresses are read, and how its registers are numbered and named.
 */
class DebugCpuArchMain {
	static function main():Void {
		expect("x86 trap", CpuArch.X86.trap == 0xCC && CpuArch.X86.trapSize == 1);
		// brk #0, which as a signed Int is negative: a saved or installed instruction must not be told apart by its sign
		expect("arm64 trap", CpuArch.Arm64.trap == -0x2BE00000 && CpuArch.Arm64.trapSize == 4);
		var trap = std.bytes.Bytes.alloc(4);
		trap.setInt32(0, CpuArch.Arm64.trap);
		expect("arm64 trap bytes", trap.toHex() == "000020d4");

		expect("general registers", CpuArch.X86.registerCount == 16 && CpuArch.Arm64.registerCount == 31);
		final first:NativeReg = NativeReg.XMM(0), link:NativeReg = 30;
		expect("float registers follow every general one",
			first.toInt() > CpuArch.Arm64.registerCount && first.isFpu() && !link.isFpu());

		expect("arm64 ret", CpuArch.isArm64Return(0xD65F03C0) && !CpuArch.isArm64Return(0xD503201F));
		expect("frameless at ret", CpuArch.isArm64Frameless(0xD65F03C0, false));
		expect("frameless before stp x29, x30", CpuArch.isArm64Frameless(0xA9BF7BFD, true));
		expect("frameless before mov x29, sp", CpuArch.isArm64Frameless(0x910003FD, true));
		expect("frameless on the entry nop", CpuArch.isArm64Frameless(0xD503201F, true));
		expect("a nop among the opcodes has a frame", !CpuArch.isArm64Frameless(0xD503201F, false));
		expect("sub sp has a frame", !CpuArch.isArm64Frameless(0xD10083FF, true));

		var signed = Pointer.make(0x12345678, 0x00A1FFFF), plain = Pointer.make(0x12345678, 0x0000FFFF);
		expect("arm64 return address loses its signature", CpuArch.Arm64.codeAddress(signed) == plain);
		expect("arm64 unsigned return address", CpuArch.Arm64.codeAddress(plain) == plain);
		expect("x86 return address", CpuArch.X86.codeAddress(signed) == signed);

		expect("arm64 x5", CpuArch.Arm64.jitRegister(32) == 5 && CpuArch.Arm64.jitRegister(19) == 19);
		expect("x86 registers", CpuArch.X86.jitRegister(12) == 12);
		expect("arm64 names", CpuArch.Arm64.registerName(0) == "x0" && CpuArch.Arm64.registerName(29) == "x29"
			&& CpuArch.Arm64.registerName(31) == "sp" && CpuArch.Arm64.floatRegisterName(8) == "d8"
			&& CpuArch.Arm64.framePointerName == "x29");
		expect("x86 names", CpuArch.X86.registerName(0) == "rax" && CpuArch.X86.registerName(15) == "r15"
			&& CpuArch.X86.floatRegisterName(1) == "xmm1" && CpuArch.X86.framePointerName == "rbp");
		expect("System V takes 6 integers in registers",
			layout([false, false, false, false, false, false, false, false],
			false) == "rdi rsi rdx rcx r8 r9 +0 +8 |16");
		expect("Windows takes 4, above its shadow space",
			layout([false, false, false, false, false, false, false], true) == "rcx rdx r8 r9 +32 +40 +48 |64");
		expect("no argument, no stack", layout([], false) == "|0");
		expect("Windows keeps its shadow space without arguments", layout([], true) == "|32");
		expect("System V counts floats apart",
			layout([true, false, true, false], false) == "xmm0 rdi xmm1 rsi |0");
		expect("Windows numbers floats by position",
			layout([true, false, true, false, true], true) == "xmm0 rdx xmm2 r9 +32 |48");
		expect("System V floats past 8 and integers past 6 share the stack, in order", layout([
			true, true, true, true, true, true, true, true, false, false, false, false, false, false, false, true
		], false) == "xmm0 xmm1 xmm2 xmm3 xmm4 xmm5 xmm6 xmm7 rdi rsi rdx rcx r8 r9 +0 +8 |16");
		println("PASS: the debugger's processor descriptions");
	}

	/** Where a call puts arguments that are floats where `floats` says: registers, stack offsets, and the stack's size. */
	static function layout(floats:Array<Bool>, isWinCall:Bool):String {
		var layout = Eval.x86CallLayout(floats, isWinCall);
		var places = [for (place in layout.places)
			switch (place) {
				case InRegister(register): register.isFpu()
					? CpuArch.X86.floatRegisterName(register.toInt() - NativeReg.FPU)
					: CpuArch.X86.registerName(register.toInt());
				case OnStack(offset): "+" + offset;
			}];
		return places.join(" ") + (places.length > 0 ? " " : "") + "|" + layout.stackSize;
	}

	static function expect(name:String, condition:Bool):Void {
		if (!condition)
			throw new Exception("Failed: " + name);
	}
}
