package editor.debug;

import editor.debug.bytecode.Data;
using editor.debug.bytecode.Tools;
import editor.debug.Value;
import editor.debug.WatchExpression;
import runtime.NumberText;
import std.regex.Regex;
import std.text.Format;

enum abstract NativeReg(Int) from Int {
	var Eax = 0;
	var Ecx = 1;
	var Edx = 2;
	var Ebx = 3;
	var Esp = 4;
	var Ebp = 5;
	var Esi = 6;
	var Edi = 7;
	var R8 = 8;
	var R9 = 9;
	var R10 = 10;
	var R11 = 11;
	var R12 = 12;
	var R13 = 13;
	var R14 = 14;
	var R15 = 15;
	/** The first float register, past every processor's general ones. **/
	public static inline var FPU = 64;
	public static function XMM(v:Int) return v + FPU;
	public inline function toInt() return this;
	public inline function isFpu() return this >= FPU;
	public inline function is64() return this >= 8 && this < 16;
}

enum VarAddress {
	ANone;
	AUndef(t:HLType);
	AOverwritten(t:HLType);
	AAddr(ptr:Pointer, t:HLType);
	AMethod(v:Value, ptr:Pointer, t:HLType);
	AEvaled(v:Value);
	AInlined(fields:Array<InlinedField>);
	ANative(v:NativeReg, t:HLType);
}

typedef VarRecord = {id:Int, start:Int, end:Int, reg:Int};

/** What a frame of an inlined function reads: its name and its variables at the frame's opcode. **/
typedef InlineScope = {
	final functionName:String;
	final locals:Array<{name:String, access:CodeGraph.LocalAccess}>;
}

/** Where a call takes one of its arguments. **/
enum ArgumentPlace {
	InRegister(register:NativeReg);
	/** `offset` bytes above the stack pointer, as it is at the call. **/
	OnStack(offset:Int);
}

typedef CallLayout = {
	/** In the arguments' order. **/
	final places:Array<ArgumentPlace>;
	/** What the stack pointer goes down by for the call, a multiple of 16: it keeps the stack aligned. **/
	final stackSize:Int;
}

class Eval {

	var align:Align;
	var abi:HlRuntimeAbi;
	var api:Api;
	var jit:JitInfo;
	var module:Module;

	var t_string:HLType = HBytes;

	var funIndex:Int = 0;
	var codePos:Int = 0;
	var nativeCodePos:Int = 0;
	var ebp:Null<Pointer>;
	var frameChildren:Array<Debugger.StackRawInfo> = [];
	var inlined:Null<InlineScope>;
	final savedRegs:Map<Int, Map<Int, Int>> = [];
	final varRecords:Map<Int, Array<VarRecord>> = [];
	final opOffsets:Map<Int, Array<Int>> = [];
	var guidNames:Null<Map<Int64, String>>;

	public static inline var TRAMPOLINE_FIDX = -1;

	public var breakRegs:Null<Array<Pointer>>;
	public var nativeBreak:Bool = false;
	public var maxArrLength:Int = 10;
	public var maxBytesLength:Int = 128;
	public var maxUnknownBytesLength:Int = 16;
	public var globalContext = false;
	public var currentThread:Int = 0;
	public var allowEvalGetters = true;
	public var printEvalCall = false;

	static var HASH_PREFIX = "$_h$";

	public function new(module:Module, api:Api, jit:JitInfo) {
		this.module = module;
		this.api = api;
		this.jit = jit;
		this.align = jit.align;
		this.abi = HlRuntimeAbi.forAlign(align);
		for (t in module.code.types)
			switch (t) {
				case HObj(o):
					switch (o.name) {
						case "String":
							t_string = t;
						default:
					}
				default:
			}
	}

	/** Selects the frame expressions read: `inlined` is set in a frame of a function inlined into `funIndex`. **/
	public function setContext(funIndex:Int, codePos:Int, nativeCodePos:Int, ebp:Null<Pointer>,
			children:Array<Debugger.StackRawInfo>, ?inlined:InlineScope) {
		this.inlined = inlined;
		this.funIndex = funIndex;
		this.codePos = codePos;
		this.nativeCodePos = nativeCodePos;
		this.ebp = ebp;
		this.frameChildren = children;
	}

	/** Reads the compiled code through `mapping`, which a reload of the module has made anew. **/
	public function useMappings(mapping:JitInfo) {
		if (mapping == jit)
			return;
		jit = mapping;
		forgetMappings();
	}

	/** Forgets what was read of the functions' compiled code, which a reload has replaced. **/
	public function forgetMappings() {
		savedRegs.clear();
		varRecords.clear();
		opOffsets.clear();
	}

	public function onBeforeBreak() {
		this.guidNames = null;
	}

	public function eval(expr:String):Null<Value> {
		if (expr == "")
			return null;
		var ext = Value.extractHint(expr);
		var v = evalExpr(WatchParser.parse(ext.expr), ext.expr);
		v.hint = ext.hint;
		// additional convert based on hint
		v = makeValueWithHint(v);
		return v;
	}

	public function setValue(expr:String, value:String):Null<Value> {
		var v = eval(value);
		if (v == null) return null;
		return setAddress(refAddress(expr), v);
	}

	// Sets what `addr` holds to `value`: in memory, or for a local the JIT keeps in a register of the stopped frame, in that
	// register of the stopped thread. Returns what was stored: `value` as the type kept there.
	public function setAddress(addr:VarAddress, value:Value):Value {
		switch (addr) {
			case AAddr(ptr, t):
				return setPtr({ptr: ptr, t: t}, value);
			case ANative(r, t):
				value = castTo(value, t);
				// a 32-bit write leaves the upper half of a 64-bit register zero, as the code that keeps it there does
				var bits = switch ([t, value.v]) {
					case [HI32, VInt(i)]: Pointer.make(i, 0);
					case [HBool, VBool(flag)]: Pointer.make(flag ? 1 : 0, 0);
					// a float register holds a Float in its low 64 bits and a Float32 in its low 32
					case [HF32 | HF64, VFloat(_)]: argumentBits(value);
					default: t.isPtr() ? getPtr(value) : null;
				}
				if (bits == null)
					throw new Exception("Don't know how to set " + t.toString());
				if (!api.writeRegister(currentThread, threadRegister(r), bits))
					throw new Exception("Can't write " + nativeRegName(r));
				return value;
			default:
				throw new Exception("Can't set this value");
		}
	}

	/** Writes `value` at `ref` and returns it as the type kept there. **/
	public function setPtr(ref:Debugger.Address, value:Value):Value {
		if (ref.ptr.isNull())
			throw new Exception("Can't set null ptr");
		value = castTo(value, ref.t);
		switch ([ref.t, value.v]) {
			case [HI32, VInt(i)]:
				writeI32(ref.ptr, i);
			case [HBool, VBool(flag)]:
				var b = new Buffer(1);
				b.setUI8(0, flag ? 1 : 0);
				writeMem(ref.ptr, b, 1);
			case [HF64, VInt(i)]:
				writeF64(ref.ptr, i);
			case [HF64, VFloat(f)]:
				writeF64(ref.ptr, f);
			case [HF32, VFloat(f)]:
				writeI32(ref.ptr, runtime.FloatBits.toInt32(f));
			default:
				if (ref.t.isPtr()) {
					var ptr = getPtr(value);
					if (ptr != null) {
						writePointer(ref.ptr, ptr);
						return value;
					}
				}
				throw new Exception("Don't know how to set " + ref.t.toString());
		}
		return value;
	}

	public function getPtr(v:Value):Null<Pointer> {
		return switch (v.v) {
			case VNull: Pointer.make(0, 0);
			case VPointer(p), VClosure(_, _, p), VMap(_, _, _, _, p): p;
			case VString(_, p), VArray(_, _, _, p), VEnum(_, _, p), VBytes(_, _, p): p;
			default: null;
		}
	}

	function castTo(v:Value, t:HLType):Value {
		if (safeCastTo(v.t, t))
			return v;
		switch ([v.v, t]) {
			case [VInt(i), HF64]:
				return new Value(VFloat(i), t, v.hint);
			case [VInt(i), HF32]:
				return new Value(VFloat(toSingle(i)), t, v.hint);
			case [VFloat(f), HF64]:
				return new Value(VFloat(f), t, v.hint);
			case [VFloat(f), HF32]:
				return new Value(VFloat(toSingle(f)), t, v.hint);
			case [VNull, _] if (t.isPtr()):
				return new Value(VNull, t, v.hint);
			default:
		}
		throw new Exception("Don't know how to cast " + v.t.toString() + " to " + t.toString());
	}

	/** `value` rounded to what a Float32 holds of it. **/
	static function toSingle(value:Float):Float
		return runtime.FloatBits.fromInt32(runtime.FloatBits.toInt32(value));

	function safeCastTo(t:HLType, to:HLType) {
		if (t.same(to))
			return true;
		if (to == HDyn)
			return t.isDynamic();
		switch ([t, to]) {
			case [HObj(p), HObj(_)], [HStruct(p), HStruct(_)] if (p.tsuper != null):
				return safeCastTo(p.tsuper, to);
			default:
		}
		return false;
	}

	// The memory what `exprSrc` names is kept in.
	public function ref(exprSrc:String):Null<Debugger.Address> {
		if (exprSrc == "")
			return null;
		switch (refAddress(exprSrc)) {
			case AAddr(ptr, t):
				return {ptr: ptr, t: t};
			default:
				throw new Exception("Can't reference " + exprSrc);
		}
	}

	// Where what `exprSrc` (a name or a field) is kept: memory, or a register in the stopped frame.
	public function refAddress(exprSrc:String):VarAddress {
		return switch (WatchParser.parse(exprSrc)) {
			case EField(obj, f):
				var v = evalExpr(obj, exprSrc);
				readFieldAddress(v, f);
			case EIdent(i):
				getVarAddress(i);
			default:
				throw new Exception("Can't get ref for " + exprSrc);
		}
	}

	public function getClosureStack(v:ValueRepr):Array<Pointer> {
		switch (v) {
			case VClosure(_, context, p) if (align.is64 && context != null):
				var stackCount = readI32(p.offset(abi.vclosureStackCount));
				return [for (i in 0...stackCount) readPointer(p.offset(abi.vclosureStackSlotOffset(i)))];
			default:
		}
		return [];
	}

	function readNatReg(r:NativeReg):Pointer {
		var breakRegs = this.breakRegs;
		if (breakRegs != null)
			return breakRegs[r.isFpu() ? 16 + r.toInt() - NativeReg.FPU : r.toInt()];
		return api.readRegister(currentThread, threadRegister(r));
	}

	/** `r` as the debugging API numbers it. **/
	static function threadRegister(r:NativeReg):Api.Register
		return r.isFpu() ? Api.Register.makeFpu(r.toInt() - NativeReg.FPU) : Api.Register.makeCpu(r.toInt());

	function getSavedRegs(fidx:Int):Map<Int, Int> {
		var regs = savedRegs.get(fidx);
		if (regs != null)
			return regs;
		regs = new Map();
		savedRegs.set(fidx, regs);
		if (fidx == TRAMPOLINE_FIDX) {
			var b = jit.trampoline;
			if (b != null)
				for (i => r in b.regs)
					regs.set(r.toInt(), b.regsOffset + i * align.ptr);
			return regs;
		}
		var vars = jit.getFunctionVars(fidx);
		if (vars == null)
			return regs;
		for (i in 0...vars.length >> 4) {
			var p = i << 4;
			if (vars.getInt32(p) >= 0)
				continue;
			var r = nativeRegIndex(vars.getInt32(p + 12));
			if (r >= 0) regs.set(r, vars.getInt32(p + 4));
		}
		return regs;
	}

	function getVarRecords(fidx:Int):Array<VarRecord> {
		var recs = varRecords.get(fidx);
		if (recs != null)
			return recs;
		recs = [];
		varRecords.set(fidx, recs);
		var vars = jit.getFunctionVars(fidx);
		if (vars == null)
			return recs;
		for (i in 0...vars.length >> 4) {
			var p = i << 4;
			var id = vars.getInt32(p);
			if (id < 0) continue;
			recs.push({id: id, start: vars.getInt32(p + 4), end: vars.getInt32(p + 8), reg: vars.getInt32(p + 12)});
		}
		return recs;
	}

	function isDirectCallee(c:Debugger.StackRawInfo, callerEbp:Null<Pointer>):Bool {
		if (c.ebp == null || callerEbp == null)
			return false;
		var base = c.ebp;
		if (c.fidx == TRAMPOLINE_FIDX) {
			var b = jit.trampoline;
			if (b == null)
				return false;
			base = base.offset(b.rbpOffset);
		}
		var buf = new Buffer(align.ptr);
		if (!api.read(base, buf, align.ptr))
			return false;
		return buf.getPointer(0, align) == callerEbp;
	}

	function readNativeRegAddress(r:NativeReg, t:HLType):VarAddress {
		if (frameChildren.length > 0) {
			var callerEbp = ebp;
			for (c in frameChildren) {
				if (!isDirectCallee(c, callerEbp))
					return AOverwritten(t);
				var offset = getSavedRegs(c.fidx).get(r.toInt());
				if (offset == null) {
					if (c.fidx == TRAMPOLINE_FIDX) return AOverwritten(t);
					callerEbp = c.ebp;
					continue;
				}
				return AAddr((c.ebp ?? Pointer.NULL).offset(offset), t);
			}
		}
		return nativeBreak ? AOverwritten(t) : ANative(r, t);
	}

	/** The value of `e`; `source` is the whole expression it is part of, for messages. **/
	function evalExpr(e:WatchExpression, source:String):Value {
		switch (e) {
			case EInt(v):
				return new Value(VInt(v), HI32);
			case EFloat(f):
				return new Value(VFloat(f), HF64);
			case EString(s):
				return new Value(VString(s, null), t_string);
			case EIdent(i):
				var v = evalPath([i]);
				if (v == null) throw new Exception("Unknown identifier " + i);
				return v;
			case EArray(v, i):
				var v = evalExpr(v, source);
				var i = evalExpr(i, source);
				switch (v.v) {
					case VArray(t, len, read, _):
						var i = toInt(i);
						return i < 0 || i >= len ? new Value(VUndef, t) : read(i);
					case VBytes(len, read, _):
						var i = toInt(i);
						return i < 0 || (len >= 0 && i >= len)
							? new Value(VUndef, HUi8) : new Value(VInt(read(i)), HUi8);
					default:
				}
				throw new Exception("Can't access " + valueStr(v) + "[" + valueStr(i) + "]");
			case EArrayDecl(vl):
				var vl = [for (v in vl) evalExpr(v, source)];
				return new Value(VArray(HDyn, vl.length, function(i) return vl[i], null), HDyn);
			case EBinop(op, e1, e2):
				switch (op) {
					case "&&":
						return mkBool(toBool(evalExpr(e1, source)) && toBool(evalExpr(e2, source)));
					case "||":
						return mkBool(toBool(evalExpr(e1, source)) || toBool(evalExpr(e2, source)));
					default:
						return evalBinop(op, evalExpr(e1, source), evalExpr(e2, source));
				}
			case ESafeField(e, f):
				var v = evalExpr(e, source);
				var none:Value = new Value(VNull, HDyn);
				if (compare(v, none) == 0) return none;
				var field = readField(v, f);
				if (field == null) throw new Exception(valueStr(v) + " has no field " + f);
				return field;
			case EField(e, f):
				var e = e;
				var path = [f];
				var v:Null<Value> = null;
				while (true) {
					switch (e) {
						case EIdent(i):
							path.unshift(i);
							var noFilePath = path.copy(), written = path.join(".");
							v = evalPath(path) ?? staticFunction(written);
							if (v == null) {
								// First not lower case id might be file name (removed in runtime)
								for (i in 0...noFilePath.length - 1) {
									if (noFilePath[i].toLowerCase() != noFilePath[i]) {
										noFilePath.remove(noFilePath[i]);
										// Only evaluate if different than path
										v = evalPath(noFilePath);
										break;
									}
								}
							}
							if (v == null)
								throw new Exception("Unknown value " + path.join("."));
							return v;
						case EField(e2, f):
							path.unshift(f);
							e = e2;
						default:
							var holder = evalExpr(e, source);
							for (f in path)
								holder = readField(holder, f)
									?? throw new Exception(valueStr(holder) + " has no field " + f);
							return holder;
					}
				}
			case ETernary(econd, e1, e2):
				if (toBool(evalExpr(econd, source)))
					return evalExpr(e1, source);
				return evalExpr(e2, source);
			case EUnop(op, e):
				return evalUnop(op, evalExpr(e, source));
			case ECall(efun, eargs):
				var vargs = [for (e in eargs) evalExpr(e, source)];
				var vfun = evalExpr(efun, source);
				switch (vfun.v) {
					case VEnum(c, values, p) if (values.length == vargs.length):
						return new Value(VEnum(c, vargs, p), vfun.t);
					case VMethod(_, obj, _):
						vargs.unshift(obj);
					case VFunction(_, _), VStaticFunction(_, _):
					default:
						throw new Exception(valueStr(vfun) + " is not a function in " + source);
				}
				var ft = switch (vfun.t) {
					case HFun(ft): ft;
					default: throw new Exception("assert");
				}
				for (i => v in vargs) {
					if (i >= ft.args.length)
						throw new Exception("Too many arguments");
					vargs[i] = castTo(v, ft.args[i]);
				}
				while (vargs.length < ft.args.length) {
					var at = ft.args[vargs.length];
					if (at.isPtr())
						vargs.push(new Value(VNull, at));
					else
						throw new Exception("Missing argument");
				}
				if (Debugger.DEBUG || printEvalCall)
					trace("EVAL " + source);
				return evalCall(vfun, vargs);
		}
	}

	/** The static function `name` (`Class.field`, after any package), which no variable or global names. **/
	function staticFunction(name:String):Null<Value> {
		var ifun = module.resolveStaticFunction(name, funIndex);
		if (ifun == null || !jit.hasFunction(ifun))
			return null;
		return new Value(VStaticFunction(ifun, jit.getFunctionPos(ifun)), module.code.functions[ifun].t);
	}

	inline function isFloat(t:HLType) {
		return t == HF32 || t == HF64;
	}

	function evalCall(vfun:Value, vargs:Array<Value>):Value {
		if (!jit.is64)
			throw new Exception("Can't call function in x32 mode : not implemented");
		var tret = switch (vfun.t) {
			case HFun(f), HMethod(f): f.ret;
			default: throw new Exception("Not a function");
		}
		var addr = switch (vfun.v) {
			case VFunction(_, p), VClosure(_, _, p): readPointer(p.offset(abi.vclosureFun));
			case VMethod(_, _, p), VStaticFunction(_, p): p;
			default: throw new Exception("Not a function");
		}
		return jit.arch == Arm64 ? callArm64(addr, vargs, tret) : callX86(addr, vargs, tret);
	}

	/** What a register holds to pass `v`. **/
	function argumentBits(v:Value):Pointer {
		switch ([v.t, v.v]) {
			case [HI32, VInt(i)]:
				return Pointer.make(i, 0);
			case [HBool, VBool(b)]:
				return Pointer.make(b ? 1 : 0, 0);
			case [HF32, VFloat(f)]:
				return Pointer.make(runtime.FloatBits.toInt32(f), 0);
			case [HF64, VFloat(f)]:
				var bits = runtime.FloatBits.toInt64(f);
				return Pointer.make(bits.low, bits.high);
			case _ if (v.t.isPtr()):
				var ptr = getPtr(v);
				if (ptr == null) {
					var msg = "Unsupported arg " + valueStr(v) + ":" + typeStr(v.t);
					msg += v.v.match(VString(_, _)) ? " literal" : " null pointer";
					throw new Exception(msg);
				}
				return ptr;
			default:
				throw new Exception("Unsupported arg " + valueStr(v) + ":" + typeStr(v.t));
		}
	}

	/**
	 * How AAPCS64, which compiled code follows, passes arguments that are floats where `floats` says: x0 to x7 and d0 to d7,
	 * counted apart, then 8-byte slots on the stack, the first lowest, as Linux and Windows have it (Apple's packs them tighter).
	 */
	public static function arm64CallLayout(floats:Array<Bool>):CallLayout {
		var general:Array<NativeReg> = [for (index in 0...8) index];
		return callLayout(floats, general, 8, 0, false);
	}

	/** The instructions that make an ARM64 call of the function in x16 and stop after it: `blr x16`, then `trap`. **/
	public static function arm64CallCode(trap:Int):std.bytes.Bytes {
		var code = new std.bytes.BytesBuffer();
		code.addInt32(0xD63F0200); // blr x16
		code.addInt32(trap);
		return code.getBytes();
	}

	/** What the stack holds, from the stack pointer up, for a call that takes `values` as `layout` says. **/
	public static function stackArguments(layout:CallLayout, values:Array<Pointer>):std.bytes.Bytes {
		var bytes = std.bytes.Bytes.alloc(layout.stackSize);
		for (i => place in layout.places)
			switch (place) {
				case OnStack(offset):
					bytes.setInt64(offset, values[i].i64);
				case InRegister(_):
			}
		return bytes;
	}

	/**
	 * Calls the function at `addr`: its arguments go in the registers of the stopped thread and on its stack, and
	 * `blr x16; brk #0` is written where it stopped. Every register is put back after.
	 */
	function callArm64(addr:Pointer, vargs:Array<Value>, tret:HLType):Value {
		var general = [for (index in 0...jit.arch.registerCount) api.readRegister(currentThread,
			Api.Register.makeCpu(index))];
		var floats = [for (index in 0...32) api.readRegister(currentThread, Api.Register.makeFpu(index))];
		var conditions = api.readRegister(currentThread, Conditions);
		var eip = api.readRegister(currentThread, Eip);
		var prevEsp = api.readRegister(currentThread, Esp);

		var layout = arm64CallLayout([for (v in vargs) isFloat(v.t)]);
		var values = [for (v in vargs) argumentBits(v)];
		var stackPointer = callStackPointer(prevEsp);
		if (layout.stackSize > 0) {
			// `stackSize` keeps the alignment the stack pointer has
			stackPointer = stackPointer.offset(-layout.stackSize);
			var stack = stackArguments(layout, values);
			var buffer = new Buffer(stack.length);
			for (i in 0...stack.length)
				buffer.setUI8(i, stack.get(i));
			writeMem(stackPointer, buffer, stack.length);
		}
		for (i => place in layout.places)
			switch (place) {
				case InRegister(register):
					if (!api.writeRegister(currentThread, threadRegister(register), values[i]))
						throw new Exception("Can't set an argument's register");
				case OnStack(_):
			}
		api.writeRegister(currentThread, Api.Register.makeCpu(16), addr);

		var completed = runCode(arm64CallCode(jit.arch.trap), eip, stackPointer);

		var result = api.readRegister(currentThread,
			isFloat(tret) ? Api.Register.makeFpu(0) : Api.Register.makeCpu(0));
		for (index => value in general)
			api.writeRegister(currentThread, Api.Register.makeCpu(index), value);
		for (index => value in floats)
			api.writeRegister(currentThread, Api.Register.makeFpu(index), value);
		api.writeRegister(currentThread, Conditions, conditions);
		api.writeRegister(currentThread, Esp, prevEsp);
		api.writeRegister(currentThread, Eip, eip);
		if (!completed)
			callThrew();
		return convertVal(result, tret);
	}

	/** The stack pointer an evaluated call starts with: below what the stopped function has at `prevEsp`, and aligned. **/
	function callStackPointer(prevEsp:Pointer):Pointer {
		var stack = prevEsp.offset(-0xFF);
		return stack.offset((-stack.toInt() & 0xFF));
	}

	/**
	 * Writes `code` at `eip`, runs it with the stack pointer at `stackPointer` up to the trap it ends with, and puts back what was
	 * there. Says whether the trap it stopped at is that one: an exception stops the program elsewhere.
	 */
	function runCode(code:std.bytes.Bytes, eip:Pointer, stackPointer:Pointer):Bool {
		var size = code.length;
		if (Debugger.DEBUG)
			trace("ASM Eval code [" + size + "] = " + code.toHex());
		var prevAsm = new Buffer(size);
		if (!api.read(eip, prevAsm, size))
			throw new Exception("assert");
		var buffer = new Buffer(size);
		for (i in 0...size)
			buffer.setUI8(i, code.get(i));
		if (!api.write(eip, buffer, size))
			throw new Exception("assert");
		api.flush(eip, size);
		var isSingleStep = (api.readRegister(currentThread, EFlags).toInt() & 256) == 256;
		if (isSingleStep)
			setSingleStep(currentThread, false);
		api.writeRegister(currentThread, Esp, stackPointer);
		// run
		resumeDebug(eip, size);
		if (isSingleStep)
			setSingleStep(currentThread, true);
		// restore
		api.write(eip, prevAsm, size);
		api.flush(eip, size);
		return api.readRegister(currentThread, Eip).sub(eip) == size;
	}

	function callThrew():Void {
		if (Debugger.DEBUG || printEvalCall)
			trace("EVAL Exception has occured");
		throw new Exception("The call threw an exception");
	}

	/**
	 * How the x86-64 C calling convention, which compiled code follows, passes arguments that are floats where `floats` says.
	 * System V has 6 general and 8 float registers, counted apart. Windows has 4 positions, each a general or a float register,
	 * and keeps 32 bytes of shadow space for the callee above its return address. What the registers do not take goes in 8-byte
	 * slots on the stack, the first lowest.
	 */
	public static function x86CallLayout(floats:Array<Bool>, isWinCall:Bool):CallLayout {
		var general:Array<NativeReg> = isWinCall ? [Ecx, Edx, R8, R9] : [Edi, Esi, Edx, Ecx, R8, R9];
		return callLayout(floats, general, isWinCall ? 4 : 8, isWinCall ? 32 : 0, isWinCall);
	}

	/**
	 * Arguments in `general` and `floatCount` float registers, which share their numbers if `byPosition`, then in stack slots
	 * `shadow` bytes up.
	 */
	static function callLayout(floats:Array<Bool>, general:Array<NativeReg>, floatCount:Int, shadow:Int,
			byPosition:Bool):CallLayout {
		var nextCpu = 0, nextFpu = 0, slots = 0;
		var places = [for (float in floats) {
			if (float) {
				var index = byPosition ? nextCpu : nextFpu;
				if (index < floatCount) {
					if (byPosition) nextCpu++ else nextFpu++;
					InRegister(NativeReg.XMM(index));
				} else
					OnStack(shadow + 8 * slots++);
			} else if (nextCpu < general.length)
				InRegister(general[nextCpu++]);
			else
				OnStack(shadow + 8 * slots++);
		}];
		return {places: places, stackSize: (shadow + 8 * slots + 15) & ~15};
	}

	/**
	 * `sub rsp, 512; fxsave64 [rsp]`: saves every float register, whole, on a stack aligned on 16 bytes. System V lets a callee
	 * use all of XMM0 to XMM15, and the stopped function may keep values in any.
	 */
	public static function x86SaveFloats(code:std.bytes.BytesBuffer):Void {
		for (byte in [0x48, 0x81, 0xEC, 0x00, 0x02, 0x00, 0x00, 0x48, 0x0F, 0xAE, 0x04, 0x24])
			code.addByte(byte);
	}

	/** `fxrstor64 [rsp]; add rsp, 512`, undoing `x86SaveFloats`. **/
	public static function x86RestoreFloats(code:std.bytes.BytesBuffer):Void {
		for (byte in [0x48, 0x0F, 0xAE, 0x0C, 0x24, 0x48, 0x81, 0xC4, 0x00, 0x02, 0x00, 0x00])
			code.addByte(byte);
	}

	function callX86(addr:Pointer, vargs:Array<Value>, tret:HLType):Value {
		var eax = Api.Register.makeCpu(0);
		// every general register: a call that throws or faults is abandoned inside the callee, which has not put back the
		// ones it uses
		var saved = [for (index in 0...16) api.readRegister(currentThread, Api.Register.makeCpu(index))];
		var eip = api.readRegister(currentThread, Eip);
		var prevEsp = api.readRegister(currentThread, Esp);
		// set registers
		var asmOut = new std.bytes.BytesBuffer();

		function pushReg(r:NativeReg) {
			if (r.is64()) asmOut.addByte(0x41);
			asmOut.addByte(0x50 + (r.toInt() & 7));
		}

		function popReg(r:NativeReg) {
			if (r.is64()) asmOut.addByte(0x41);
			asmOut.addByte(0x58 + (r.toInt() & 7));
		}

		function setReg(r:NativeReg, ptr:Pointer) {
			if (r.isFpu()) {
				setReg(Eax, ptr);
				// movq xmm?, rax
				asmOut.addByte(0x66);
				asmOut.addByte(0x48);
				asmOut.addByte(0x0F);
				asmOut.addByte(0x6E);
				asmOut.addByte(0xC0 | (r.toInt() & 7) << 3);
				return;
			}
			var r64 = 8;
			if (r.is64()) r64 |= 1;
			asmOut.addByte(0x40 | r64);
			asmOut.addByte(0xB8 + (r.toInt() & 7));
			asmOut.addInt64(ptr.i64);
		}

		/** `sub rsp, size` or, with `opcode` 0xC4, `add rsp, size`. **/
		function moveStack(opcode:Int, size:Int) {
			asmOut.addByte(0x48);
			asmOut.addByte(0x81);
			asmOut.addByte(opcode);
			asmOut.addInt32(size);
		}

		// Save all SCRATCH_REGS because we might be in the middle of a function
		var savedRegs = jit.isWinCall ? [Ecx, Edx, R8, R9, R10, R11] : [Edi, Esi, Edx, Ecx, R8, R9, R10, R11];
		// an even number of them, so the stack stays aligned for the float registers below
		for (r in savedRegs)
			pushReg(r);
		x86SaveFloats(asmOut);
		var layout = x86CallLayout([for (v in vargs) isFloat(v.t)], jit.isWinCall);
		var values = [for (v in vargs) argumentBits(v)];
		// the pushes above leave the stack aligned, as `stackSize` does
		if (layout.stackSize > 0)
			moveStack(0xEC, layout.stackSize);
		// the stack first, as it goes through rax
		for (i => place in layout.places)
			switch (place) {
				case OnStack(offset):
					setReg(Eax, values[i]);
					// mov [rsp + offset], rax
					asmOut.addByte(0x48);
					asmOut.addByte(0x89);
					asmOut.addByte(0x84);
					asmOut.addByte(0x24);
					asmOut.addInt32(offset);
				case InRegister(_):
			}
		for (i => place in layout.places)
			switch (place) {
				case InRegister(register): setReg(register, values[i]);
				case OnStack(_):
			}
		// insert call asm
		setReg(Eax, addr);
		asmOut.addByte(0xFF); // call eax
		asmOut.addByte(0xD0);
		if (layout.stackSize > 0)
			moveStack(0xC4, layout.stackSize);
		switch (tret) {
			case HF32:
				asmOut.addInt32(0x10EC8348); // sub rsp, 16
				// movss [rsp], xmm0
				asmOut.addInt32(0x04110FF3);
				asmOut.addByte(0x24);
				popReg(Eax);
				asmOut.addInt32(0x08C48348); // add rsp, 8
			case HF64:
				asmOut.addInt32(0x10EC8348); // sub rsp, 16
				// movsd [rsp], xmm0
				asmOut.addInt32(0x04110FF2);
				asmOut.addByte(0x24);
				popReg(Eax);
				asmOut.addInt32(0x08C48348); // add rsp, 8
			default:
				// use RAX
		}
		x86RestoreFloats(asmOut);
		for (i in 0...savedRegs.length)
			popReg(savedRegs[savedRegs.length - 1 - i]);
		asmOut.addByte(0xCC); // break
		var stackPointer = callStackPointer(prevEsp);
		var completed = runCode(asmOut.getBytes(), eip, stackPointer);
		var ptr = api.readRegister(currentThread, eax);
		function restoreRegisters() {
			for (index in 0...16)
				api.writeRegister(currentThread, Api.Register.makeCpu(index), saved[index]);
			api.writeRegister(currentThread, Eip, eip);
		}
		restoreRegisters();
		if (!completed) {
			// The callee left the float registers as it had them: run the part that puts them back, from what the call saved on
			// the stack. The general registers go back first, as the thread does not survive a resume with those the throw left.
			var restore = new std.bytes.BytesBuffer();
			x86RestoreFloats(restore);
			restore.addByte(0xCC);
			runCode(restore.getBytes(), eip, stackPointer.offset(-savedRegs.length * 8 - 512));
			restoreRegisters();
			callThrew();
		}
		return convertVal(ptr, tret);
	}

	/** Runs the program up to its next trap, its breakpoints out of the way; the `size` bytes at `code` are the call's. **/
	public dynamic function resumeDebug(code:Pointer, size:Int) {
		throw new Exception("Not implemented");
	}

	public dynamic function setSingleStep(tid:Int, set:Bool) {
		throw new Exception("Not implemented");
	}

	function getNum(v:Value):Float {
		return switch (v.v) {
			case VInt(i): i;
			case VFloat(f): f;
			default: throw new Exception(valueStr(v) + " should be a number");
		}
	}

	function getInt(v:Value):Int {
		return switch (v.v) {
			case VInt(i): i;
			default: throw new Exception(valueStr(v) + " should be a number");
		}
	}

	function getInt64(v:Value):Int64 {
		return switch (v.v) {
			case VInt64(i): i;
			case VInt(i): i;
			default: throw new Exception(valueStr(v) + " should be a number");
		}
	}

	function compare(a:Value, b:Value):Int {
		switch [a.v, b.v] {
			case [VInt(_) | VFloat(_), VInt(_) | VFloat(_)]:
				var d = getNum(a) - getNum(b);
				return d == 0 ? 0 : d > 0 ? 1 : -1;
			case [VInt64(_), VInt(_) | VInt64(_)], [VInt(_), VInt64(_)]:
				var d = getInt64(a) - getInt64(b);
				return d == 0 ? 0 : d > 0 ? 1 : -1;
			case [VBool(ab), VBool(bb)]:
				return ab == bb ? 0 : ab ? 1 : -1;
			case [VPointer(_) | VNull, VPointer(_) | VNull]:
				return (getPtr(a) ?? Pointer.NULL).sub(getPtr(b) ?? Pointer.NULL);
			case [VString(as, _), VString(bs, _)]:
				return std.Comparison.compare(as, bs);
			case [VString(_, _), VNull]:
				return 1;
			case [VNull, VString(_, _)]:
				return -1;
			case [VEnum(ac, avalues, _), VEnum(bc, bvalues, _)]:
				switch [a.t, b.t] {
					case [HEnum(aproto), HEnum(bproto)] if (aproto == bproto):
						if (ac == bc && avalues.length == bvalues.length) {
							for (i in 0...avalues.length)
								if (compare(avalues[i], bvalues[i]) != 0)
									return -1;
							return 0;
						}
						for (c in aproto.constructs) {
							if (c.name == ac) return -1;
							if (c.name == bc) return 1;
						}
					default:
				}
				return -1;
			default:
				throw new Exception("Don't know how to compare " + a.v.getName() + " and " + b.v.getName());
		}
	}

	function mkBool(b:Bool):Value {
		return new Value(VBool(b), HBool);
	}

	function evalBinop(op:String, v1:Value, v2:Value):Value {
		inline function numOp(f:Float->Float->Float):Value {
			var f1 = getNum(v1);
			var f2 = getNum(v2);
			var ret = f(f1, f2);
			var iret = ret.toInt();
			return iret == ret ? new Value(VInt(iret), HI32) : new Value(VFloat(ret), HF64);
		}
		inline function iop(f:Int->Int->Int):Value {
			var f1 = getInt(v1);
			var f2 = getInt(v2);
			var ret = f(f1, f2);
			return new Value(VInt(ret), HI32);
		}
		return switch (op) {
			case "+": numOp((a, b) -> a + b);
			case "-": numOp((a, b) -> a - b);
			case "*": numOp((a, b) -> a * b);
			case "/": numOp((a, b) -> a / b);
			case "%": numOp((a, b) -> a % b);
			case ">>": iop((a, b) -> a >> b);
			case ">>>": iop((a, b) -> a >>> b);
			case "<<": iop((a, b) -> a << b);
			case "|": iop((a, b) -> a | b);
			case "&": iop((a, b) -> a & b);
			case "^": iop((a, b) -> a ^ b);
			case "==": mkBool(compare(v1, v2) == 0);
			case "!=": mkBool(compare(v1, v2) != 0);
			case ">": mkBool(compare(v1, v2) > 0);
			case "<": mkBool(compare(v1, v2) < 0);
			case ">=": mkBool(compare(v1, v2) >= 0);
			case "<=": mkBool(compare(v1, v2) <= 0);
			default:
				throw new Exception("Can't eval " + valueStr(v1) + " " + op + " " + valueStr(v2));
		}
	}

	function evalUnop(op:String, v:Value):Value {
		return switch (op) {
			case "-":
				switch (v.v) {
					case VInt(i): new Value(VInt(-i), v.t);
					case VFloat(f): new Value(VFloat(-f), v.t);
					default: getNum(v);
						throw new Exception("assert");
				}
			case "!":
				switch (v.v) {
					case VBool(b): mkBool(!b);
					case VNull: mkBool(true);
					default: throw new Exception("Can't do !" + valueStr(v));
				}
			default:
				throw new Exception("Can't eval " + op + valueStr(v));
		}
	}

	function defVal(t:HLType):Value {
		return switch (t) {
			case HUi8, HUi16, HI32, HI64: new Value(VInt(0), t);
			case HF32, HF64: new Value(VFloat(0.0), t);
			case HBool: new Value(VBool(false), t);
			default: new Value(VNull, t);
		}
	}

	function evalInt(expr:String):Int {
		var v = eval(expr);
		return v == null ? 0 : toInt(v);
	}

	function toInt(v:Value):Int {
		switch (v.v) {
			case VNull, VUndef:
				return 0;
			case VInt(i):
				return i;
			case VFloat(f):
				return f.toInt();
			default:
				throw new Exception("Can't cast " + valueStr(v) + " to int");
		}
	}

	function toBool(v:Value):Bool {
		switch (v.v) {
			case VNull, VUndef:
				return false;
			case VBool(b):
				return b;
			default:
				throw new Exception("Can't cast " + valueStr(v) + " to bool");
		}
	}

	function getVar(name:String):Null<Value> {
		return switch (name) {
			case "true": mkBool(true);
			case "false": mkBool(false);
			case "null": new Value(VNull, HDyn);
			case "$ret":
				var t = module.getGraph(funIndex).getReturnReg(codePos);
				if (t == null)
					return null;
				return convertVal(api.readRegister(currentThread,
					t == HF64 || t == HF32 ? Api.Register.makeFpu(0) : Api.Register.makeCpu(0)), t);
			default:
				fetchAddr(getVarAddress(name));
		}
	}

	function getVarAddress(name:String, ?prefix:String, ?localsRaw:Array<String>, localOnly = false):VarAddress {
		var fullname = prefix == null ? name : prefix + "." + name;
		var a = getVarAddressRaw(fullname, localOnly);
		if (a != ANone)
			return a;

		if (localsRaw == null) {
			var g = module.getGraph(funIndex), scope = inlined;
			if (scope == null)
				localsRaw = g.getLocalsRaw(codePos).concat(g.getArgsRaw());
			else
				localsRaw = [for (local in scope.locals) local.name];
		}

		// Inlined constructor variables
		var relatedLocals = [];
		for (r in localsRaw) {
			var names = r.split(".");
			if (names.length <= 1 || names[0] != name) continue;
			relatedLocals.push(r.removePrefix(name + "."));
		}
		if (relatedLocals.length == 0)
			return ANone;

		var fnames = [];
		for (r in relatedLocals) {
			var name = r.split(".")[0];
			if (fnames.contains(name)) continue;
			fnames.push(name);
		}
		var fields = [for (n in fnames) {name: n, addr: getVarAddress(n, fullname, relatedLocals, true)}];
		return AInlined(fields);
	}

	/** Where a closure's context keeps the captured variable `loc`. **/
	function contextOffset(loc:CodeGraph.LocalAccess):Int {
		var container = loc.container, index = loc.index;
		if (container == null || index == null) throw new Exception("assert");
		return module.getEnumProto(container)[0].params[index].offset;
	}

	/** The variable `name` of the selected frame. **/
	function findLocal(name:String):Null<CodeGraph.LocalAccess> {
		var scope = inlined;
		if (scope == null)
			return module.getGraph(funIndex).getLocal(name, codePos);
		for (local in scope.locals)
			if (local.name == name)
				return local.access;
		return null;
	}

	function getVarAddressRaw(name:String, localOnly:Bool):VarAddress {
		// locals
		var loc = findLocal(name);
		if (loc != null && !globalContext) {
			var v = readRegAddress(loc.rid, loc);
			if (loc.index != null) {
				switch (v) {
					case AUndef(_):
						return AUndef(loc.t);
					case AOverwritten(_):
						return AOverwritten(loc.t);
					case AAddr(ptr, _):
						return AAddr(readPointer(ptr).offset(contextOffset(loc)), loc.t);
					case ANative(r, _):
						return AAddr(readNatReg(r).offset(contextOffset(loc)), loc.t);
					default:
						throw new Exception("assert");
				}
			}
			return v;
		}
		if (localOnly)
			return ANone;

		// register
		if (Regex.compile("^\\$[0-9]+$").unwrap().isMatch(name))
			return readRegAddress(NumberText.parseIntPrefix(name.removePrefix("$")) ?? 0);

		// this variable
		if (findLocal("this") != null && !globalContext) {
			var vthis = getVar("this");
			if (vthis != null) {
				var f = readFieldAddress(vthis, name);
				if (f != ANone)
					return f;
				// static var
				switch (vthis.t) {
					case HObj(o) if (o.globalValue != null):
						var path = o.name.split(".");
						path.push(name);
						var f = getGlobalAddress(path);
						if (f != ANone)
							return f;
					default:
				}
			}
		}

		// static
		var ctx = inlined == null ? module.getMethodContext(funIndex) : null;
		var tpack:Null<Array<String>> = null;
		var scope = inlined;
		if (scope != null && !globalContext) {
			// the statics of the class of the inlined function
			var path = scope.functionName.split(".");
			path.pop();
			if (path.length > 0) {
				var member = path.copy();
				member.push(name);
				var found = getGlobalAddress(member);
				if (found != ANone)
					return found;
				path.pop();
				tpack = path;
			}
		}
		if (ctx != null && !globalContext) {
			var t:Null<ObjPrototype> = ctx.obj, global = ctx.obj.globalValue;
			if (global != null)
				t = switch (module.code.globals[global]) {
					case HObj(p): p;
					default: null;
				}
			if (t != null) {
				var path = t.name.split(".");
				var tname = path.pop() ?? "";
				if (tname.startsWith("$")) {
					path.push(tname.removePrefix("$"));
					for (f in t.fields)
						if (f.name == name) {
							path.push(name);
							return getGlobalAddress(path);
						}
					path.pop();
					tpack = path;
				}
			}
		}

		// global
		var g = getGlobalAddress([name]);
		if (g != ANone)
			return g;

		// global (current package)
		if (tpack != null && tpack.length > 0) {
			tpack.push(name);
			var g = getGlobalAddress(tpack);
			if (g != ANone)
				return g;
		}

		return ANone;
	}

	function evalPath(path:Array<String>):Null<Value> {
		var v = getVar(path[0]);
		if (v != null) {
			path.shift();
			while (v != null && path.length > 0) {
				var p = path[0];
				v = readField(v, p);
				if (v != null) path.shift();
			}
		} else {
			if (path[0] == "std")
				path.shift();
			v = fetchAddr(getGlobalAddress(path));
		}
		return v;
	}

	function getGlobalAddress(path:Array<String>):VarAddress {
		var g = module.resolveGlobal(path);
		if (g == null)
			return ANone;
		var addr = AAddr(jit.globals.offset(g.offset), g.type);
		while (addr != ANone && path.length > 0) {
			var holder = fetchAddr(addr);
			addr = holder == null ? ANone : readFieldAddress(holder, path[0]);
			if (addr != ANone) path.shift();
		}
		return addr;
	}

	function escape(s:String) {
		s = s.split("\\").join("\\\\");
		s = s.split("\n").join("\\n");
		s = s.split("\r").join("\\r");
		s = s.split("\t").join("\\t");
		s = s.split('"').join('\\"');
		return s;
	}

	public function typeStr(t:HLType, depth = 0):String {
		switch (t) {
			case HVirtual(fields) if (fields.length > 0 && depth < 3):
				return "{ " + [for (f in fields) f.name + " : " + typeStr(f.t, depth + 1)].join(", ") + " }";
			case HDynObj, HVirtual(_):
				return "{...}";
			case HAbstract(name):
				return "#" + name;
			case HNull(t):
				return typeStr(t);
			default:
				var s = t.toString();
				return s == "" ? "<" + runtime.EnumOf.enumConstructor(t) + ">" : s;
		}
	}

	public function valueStr(v:Value, maxStringRec = 3):String {
		if (maxStringRec < 0 && v.t.isPtr())
			return "<...>";
		maxStringRec--;
		var str = switch (v.v) {
			case VUndef: "undef"; // null read / outside bounds
			case VOverwritten: "overwritten";
			case VNull: "null";
			case VInt(i):
				switch (v.hint) {
					case HHex: Value.intStr(i, 16);
					case HBin: Value.intStr(i, 2);
					case HGuid: Value.int64GuidStr(i);
					case HEnumFlags(t):
						var eproto = module.resolveEnum(t);
						if (eproto == null)
							throw new Exception("Can't resolve enum " + t);
						Value.intEnumFlags(i, eproto);
					case HEnumIndex(t):
						var eproto = module.resolveEnum(t);
						if (eproto == null)
							throw new Exception("Can't resolve enum " + t);
						Value.intEnumIndex(i, eproto);
					case HCdbEnum(t):
						var enames = eval(t + ".NAMES");
						if (enames == null)
							throw new Exception("Can't resolve CDB " + t + ".NAMES");
						switch (enames.v) {
							case VArray(_, _, read, _):
								valueStr(read(i));
							default:
								throw new Exception("Can't resolve CDB " + t + ".NAMES array");
						}
					default: "" + i;
				}
			case VInt64(i):
				switch (v.hint) {
					case HBin: Value.int64Str(i, 2);
					case HHex: Value.int64Str(i, 16);
					case HGuid: Value.int64GuidStr(i);
					default: "" + i;
				}
			case VFloat(i):
				switch (v.hint) {
					case HHex:
						var i64 = std.Int64.fromFloat(i);
						var is32 = i64.high == (i64.low >> 31);
						is32 ? Value.intStr(i64.low, 16) : Value.int64Str(i64, 16);
					case HBin:
						var i64 = std.Int64.fromFloat(i);
						var is32 = i64.high == (i64.low >> 31);
						is32 ? Value.intStr(i64.low, 2) : Value.int64Str(i64, 2);
					case HGuid:
						var i64 = std.Int64.fromFloat(i);
						Value.int64GuidStr(i64);
					default: "" + i;
				}
			case VBool(b): b ? "true" : "false";
			case VPointer(_):
				switch (v.t) {
					case HObj(p), HStruct(p): p.name.splitOnceLast(".")?.after ?? p.name; // short form (no package)
					default: typeStr(v.t);
				}
			case VString(s, _):
				switch (v.hint) {
					case HNoEscape:
						"\"" + s + "\"";
					default:
						"\"" + escape(s) + "\"";
				}
			case VClosure(f, d, _), VMethod(f, d, _): funStr(f,
				v.hint == HPointer) + "[" + (d == null ? "null" : valueStr(d, maxStringRec)) + "]";
			case VFunction(f, _): funStr(f, v.hint == HPointer);
			case VStaticFunction(ifun, code): funStr(FIndex(ifun, code), v.hint == HPointer);
			case VArray(_, length, read, _):
				var hasDispValue = false;
				for (i in 0...length) {
					var v = read(i);
					if (!v.t.match(HDynObj | HVirtual(_))) {
						hasDispValue = true;
						break;
					}
				}
				if (!hasDispValue && length > 0)
					"[...]" + (length > maxArrLength ? ":" + length : "");
				else if (length <= maxArrLength)
					"[" + [for (i in 0...length) valueStr(read(i), maxStringRec)].join(", ") + "]";
				else {
					var arr = [for (i in 0...maxArrLength) valueStr(read(i), maxStringRec)];
					arr.push("...");
					"[" + arr.join(",") + "]:" + length;
				}
			case VBytes(length, read, _):
				switch (v.hint) {
					case HReadBytes(t, pos):
						var pos = evalInt(pos);
						valueStr(readBytesAt(length, read, t, pos));
					default:
						var blen = length < 0
							? maxUnknownBytesLength : (length < maxBytesLength ? length : maxBytesLength);
						var bytes = std.bytes.Bytes.alloc(blen);
						var count = 0;
						while (count < blen) {
							var b:Null<Int> = if (length < 0 && count > 0) try read(count) catch (_:Exception) null
								else read(count);
							if (b == null) break;
							bytes.set(count, b);
							count++;
						}
						var hex = bytes.sub(0, count).toHex().toUpperCase();
						if (length < 0)
							"0x" + hex + "...";
						else
							length + ":0x" + hex + (length > maxBytesLength ? "..." : "");
				}
			case VMap(_, 0, _, _, _):
				"{}";
			case VMap(_, nkeys, readKey, readValue, _):
				var max = nkeys < maxArrLength ? nkeys : maxArrLength;
				var content = [for (i in 0...max) {
					var k = readKey(i);
					valueStr(k, maxStringRec) + "=>" + valueStr(readValue(i), maxStringRec);
				}];
				if (max != nkeys) {
					content.push("...");
					content.join(",") + ":" + nkeys;
				} else
					content.join(",");
			case VMapPair(key, value):
				valueStr(key, maxStringRec) + "=>" + valueStr(value, maxStringRec);
			case VType(t):
				typeStr(t);
			case VEnum(c, values, _):
				if (values.length == 0)
					c
						else c + "(" + [for (v in values) valueStr(v, maxStringRec)].join(", ") + ")";
			case VInlined(fields):
				"{ " + [for (f in fields) f.name + " : " + fieldStr(f, maxStringRec)].join(", ") + " }";
			case VGuid(i, name):
				switch (v.hint) {
					case HBin: Value.int64Str(i, 2);
					case HHex: Value.int64Str(i, 16);
					default:
						var str = Value.int64GuidStr(i);
						if (name != null)
							str = '$name ($str)';
						str;
				}
		}
		return str;
	}

	function fieldStr(f:InlinedField, maxStringRec:Int):String {
		var value = fetchAddr(f.addr);
		return value == null ? "null" : valueStr(value, maxStringRec);
	}

	function readBytesAt(length:Int, read:Int->Int, t:HLType, pos:Int):Value {
		var blen = align.typeSize(t);
		if (pos < 0 || (length >= 0 && pos > length - blen))
			throw new Exception("Out of bound [0," + (length < 0
				? "???" : "" + length) + ") for " + pos + "+" + (blen - 1));
		var bytes = std.bytes.Bytes.alloc(blen);
		for (i in 0...blen)
			bytes.set(i, read(pos + i));
		return switch (t) {
			case HUi8: new Value(VInt(bytes.get(0)), t);
			case HUi16: new Value(VInt(bytes.getUInt16(0)), t);
			case HI32: new Value(VInt(bytes.getInt32(0)), t);
			case HI64: new Value(VInt64(bytes.getInt64(0)), t);
			case HF32: new Value(VFloat(bytes.getFloat(0)), t);
			case HF64: new Value(VFloat(bytes.getDouble(0)), t);
			default:
				throw new Exception("assert");
		}
	}

	public function funStr(f:FunRepr, withAddr:Bool) {
		return switch (f) {
			case FUnknown(p): "fun(" + p.toString() + ")";
			case FIndex(i, p): "fun(" + getFunctionName(i) + (withAddr ? "@" + p.toString() : "") + ")";
		}
	}

	function getFunctionName(idx:Int) {
		var s = module.resolveSymbol(idx, 0);
		return s.file + ":" + s.line;
	}

	function framePointer():Pointer
		return ebp ?? Pointer.NULL;

	function decodeNativeReg(reg:Int, t:HLType):VarAddress {
		if (reg & 0x40000000 != 0x40000000)
			return AUndef(t);
		var r = reg & 0x7F;
		if (r >= 0x40)
			return ANative(NativeReg.XMM(r - 0x40), t);
		r = jit.arch.jitRegister(r);
		if (reg & 0x10000000 != 0) {
			if (r != 5) // RBP offset
				return AUndef(t);
			var offset = (reg < 0 ? (reg | 0xF0000000) : (reg & 0x0FFFFFFF)) >> 7;
			return AAddr(framePointer().offset(offset), t);
		}
		return ANative(cast r, t);
	}

	function nativeRegIndex(reg:Int):Int {
		return switch (decodeNativeReg(reg, HDyn)) {
			case ANative(r, _): r.toInt();
			default: -1;
		}
	}

	function getOpOffsets(fidx:Int):Array<Int> {
		var offs = opOffsets.get(fidx);
		if (offs != null)
			return offs;
		var start = jit.getFunctionPos(fidx);
		offs = [for (i in 0...module.code.functions[fidx].ops.length) jit.getCodePos(fidx, i).sub(start)];
		opOffsets.set(fidx, offs);
		return offs;
	}

	function getRecordBlock(fidx:Int, start:Int):Int {
		var offs = getOpOffsets(fidx);
		var starts = module.getGraph(fidx).getBlockStarts();
		var min = 0, max = starts.length;
		while (min < max) {
			var mid = (min + max) >> 1;
			if (offs[starts[mid]] <= start + 1) min = mid + 1 else max = mid;
		}
		return starts[min == 0 ? 0 : min - 1];
	}

	function getRegOverwritePos(recs:Array<VarRecord>, index:Int, until:Int):Int {
		var rec = recs[index];
		var nreg = nativeRegIndex(rec.reg);
		if (nreg < 0)
			return -1; // stack slots are not shared between variables
		var pos = -1;
		for (o in recs) {
			if (o.id == rec.id || nativeRegIndex(o.reg) != nreg)
				continue;
			if (o.start > rec.start && o.start <= until && (pos < 0 || o.start < pos))
				pos = o.start;
		}
		return pos;
	}

	function readRegAddress(index:Int, ?loc:CodeGraph.LocalAccess):VarAddress {
		var regs = module.getFunctionRegs(funIndex);
		if (index < 0 || index >= regs.length)
			return ANone;
		var r = regs[index];
		if (!module.getGraph(funIndex).isRegisterWritten(index, codePos))
			return AUndef(r.t);
		if (jit.hlVersion >= 2) {
			if (loc == null)
				return AUndef(r.t);
			var recs = getVarRecords(funIndex);
			var funPos = nativeCodePos - jit.getNativeCodePos(jit.getFunctionPos(funIndex));
			// an id has one record per assign and merge, all valid until the end of the scope :
			// the live one is the one that starts last before us, among those whose block
			// dominates us - a merge only holds the value on the paths reaching its join
			var graph = module.getGraph(funIndex);
			var found = -1;
			for (i in 0...recs.length) {
				var rec = recs[i];
				if (rec.id != loc.vid)
					continue;
				if (funPos < rec.start || funPos >= rec.end)
					continue;
				if (!graph.dominates(getRecordBlock(funIndex, rec.start), codePos))
					continue;
				if (found < 0 || rec.start > recs[found].start)
					found = i;
			}
			if (found < 0)
				return AUndef(r.t);
			if (getRegOverwritePos(recs, found, funPos) >= 0)
				return AOverwritten(r.t);
			return switch (decodeNativeReg(recs[found].reg, r.t)) {
				case ANative(nreg, t): readNativeRegAddress(nreg, t);
				case a: a;
			}
		}
		return AAddr(framePointer().offset(r.offset), r.t);
	}

	public function nativeRegName(r:NativeReg):String {
		var i = r.toInt();
		return r.isFpu() ? jit.arch.floatRegisterName(i - NativeReg.FPU) : jit.arch.registerName(i);
	}

	function hexOffset(v:Int) {
		return (v < 0 ? "-0x" : "+0x") + Format.hex(v < 0 ? -v : v).toUpperCase();
	}

	function nativeLocStr(reg:Int):String {
		return switch (decodeNativeReg(reg, HDyn)) {
			case ANative(r, _):
				nativeRegName(r);
			case AAddr(ptr, _):
				"[" + jit.arch.framePointerName + hexOffset(ptr.sub(framePointer())) + "]";
			default:
				"<undefined>";
		}
	}

	function varIdStr(f:editor.debug.bytecode.Data.HLFunction, id:Int) {
		var nargs = switch (f.t) {
			case HFun(ft): ft.args.length;
			default: 0;
		};
		var names = [];
		if (id < nargs) {
			var args = [for (a in f.assigns) if (a.position == -1) a.varName];
			var index = id - (nargs - args.length);
			if (index >= 0 && index < args.length) names.push(module.code.strings[args[index]]);
		} else
			for (a in f.assigns)
				if (a.position == id - nargs) names.push(module.code.strings[a.varName]);
		var name = names.length == 0 ? "?" : names.join("|");
		return id < nargs ? 'arg$id "$name"' : '"$name" @op ${id - nargs}';
	}

	public function getContextStr() {
		var f = module.code.functions[funIndex];
		var s = module.resolveSymbol(funIndex, codePos);
		return 'fun@${f.findex} ${s.file}:${s.line} (fidx=$funIndex, op=$codePos)';
	}

	public function getHLRegs():Array<String> {
		var out = [];
		var f = module.code.functions[funIndex];

		out.push("-- register types --");
		for (i in 0...f.regs.length)
			out.push('R$i : ${typeStr(f.regs[i])}');

		out.push("-- assigns --");
		if (f.assigns.length == 0)
			out.push("<none> (module compiled without -D hl-debug ?)");
		else {
			var argIndex = 0;
			for (a in f.assigns) {
				var name = module.code.strings[a.varName];
				if (a.position == -1)
					out.push('arg${argIndex++} "$name"');
				else if (a.position < -1)
					out.push('capture "$name" in R${ -a.position - 2 }');
				else {
					var op = a.position < f.ops.length ? " " + '${f.ops[a.position]}' : " <out of range>";
					out.push('"$name" @op ${a.position}$op');
				}
			}
		}
		return out;
	}

	public function getDebugRegs():Array<String> {
		var out = [];
		var g = module.getGraph(funIndex);
		var names = g.getArgsRaw().concat(g.getLocalsRaw(codePos));
		if (names.length == 0) {
			out.push("<no variable in scope>");
			return out;
		}
		for (n in names) {
			var loc = g.getLocal(n, codePos);
			if (loc == null)
				out.push('$n = <not resolved>');
			else
				out.push('$n = R${loc.rid} (${typeStr(loc.t)})');
		}
		return out;
	}

	public function getNatRegs(?fidx:Int):Array<String> {
		var out = [];
		if (fidx == null) fidx = funIndex;
		var recs = getVarRecords(fidx);
		if (recs.length == 0) {
			out.push("<empty>");
			return out;
		}
		var f = module.code.functions[fidx];
		for (i in 0...recs.length) {
			var rec = recs[i];
			var over = getRegOverwritePos(recs, i, rec.end - 1);
			var overStr = over < 0 ? "" : ' overwritten @+0x${Format.hex(over).toUpperCase()}';
			out.push('${varIdStr(f, rec.id)} [+0x${Format.hex(rec.start).toUpperCase()},+0x${Format.hex(rec.end).toUpperCase()}) = ${nativeLocStr(rec.reg)}$overStr');
		}
		var saved = getSavedRegs(fidx);
		if (saved.keys().hasNext()) {
			out.push("-- saved registers --");
			for (r => offset in saved)
				out.push('${nativeRegName(r)} = [${jit.arch.framePointerName}${hexOffset(offset)}]');
		}
		return out;
	}

	public function convertVal(p:Pointer, t:HLType):Value {
		var v = switch (t) {
			case HVoid:
				VNull;
			case HUi8, HUi16, HI32:
				VInt(p.i64.low);
			case HI64:
				VInt64(std.Int64.make(p.i64.high, p.i64.low));
			case HF64:
				VFloat(runtime.FloatBits.fromInt64(std.Int64.make(p.i64.high, p.i64.low)));
			case HF32:
				// a float register, or a returned Float32, has it in its low half
				VFloat(runtime.FloatBits.fromInt32(p.i64.low));
			case HBool:
				VBool(p.toInt() & 0xFF != 0);
			case HGUID:
				var i64 = std.Int64.make(p.i64.high, p.i64.low);
				VGuid(i64, getGuidName(i64));
			default:
				return valueCast(p, t);
		};
		return new Value(v, t);
	}

	public function readVal(p:Pointer, t:HLType):Value {
		var v = switch (t) {
			case HVoid:
				VNull;
			case HUi8:
				var m = readMem(p, 1);
				VInt(m.getUI8(0));
			case HUi16:
				var m = readMem(p, 2);
				VInt(m.getUI16(0));
			case HI32:
				VInt(readI32(p));
			case HI64:
				VInt64(std.Int64.make(readI32(p.offset(4)), readI32(p)));
			case HF32:
				var m = readMem(p, 4);
				VFloat(m.getF32(0));
			case HF64:
				var m = readMem(p, 8);
				VFloat(m.getF64(0));
			case HBool:
				var m = readMem(p, 1);
				VBool(m.getUI8(0) != 0);
			case HPacked(t):
				return new Value(VPointer(p), t.v);
			case HGUID:
				var i64 = std.Int64.make(readI32(p.offset(4)), readI32(p));
				var name = getGuidName(i64);
				return new Value(VGuid(i64, name), t);
			default:
				p = readPointer(p);
				return valueCast(p, t);
		};
		return new Value(v, t);
	}

	/** Resolves a field's byte offset in `o` from the bytecode prototype, falling back when field metadata is absent. */
	function objectFieldOffset(o:ObjPrototype, name:String, fallback:Int):Int {
		var field = module.getObjectProto(o, false).fields.get(name);
		return field != null ? field.offset : fallback;
	}

	public function readArrayAddress(value:Value, index:Int):VarAddress {
		switch (value.v) {
			case VArray(t, len, _, ptr) if (index >= 0 && index < len && ptr != null):
				var offset = align.typeSize(t) * index;
				switch (readType(ptr)) {
					case HArray:
						return AAddr(arrayElements(ptr).offset(offset), t);
					case HObj(o):
						// ArrayObj keeps a NativeArray of pointers (`array`), ArrayBytes its raw bytes (`bytes`).
						var proto = module.getObjectProto(o, false);
						var field = proto.fields.get("array") ?? proto.fields.get("bytes");
						var contentOffset = field != null ? field.offset : abi.vobjSize + align.ptr;
						var isNativeArray = field != null ? field.t.match(HArray) : t.isPtr();
						var content = readPointer(ptr.offset(contentOffset));
						return AAddr((isNativeArray ? arrayElements(content) : content).offset(offset), t);
					default:
						var content = readPointer(ptr.offset(abi.vobjSize + align.ptr));
						return AAddr((t.isPtr() ? arrayElements(content) : content).offset(offset), t);
				}
			default:
		}
		return ANone;
	}

	function valueCast(p:Pointer, t:HLType):Value {
		if (p.isNull())
			return new Value(VNull, t);
		var v = VPointer(p);
		switch (t) {
			case HObj(o):
				t = readType(p);
				switch (t) {
					case HObj(o2): o = o2;
					default:
				}
				var objectName = o.name.removePrefix("$");
				switch (objectName) {
					case "String":
						var bytes = readPointer(p.offset(abi.vstringBytes));
						// Three fields are a UTF-8 String, its length in bytes; two, a stock one, in UTF-16 units.
						var str = if (o.fields.length >= 3) {
							var byteLength = readI32(p.offset(abi.vstringLength));
							readUTF8(bytes, byteLength);
						} else {
							var length = readI32(p.offset(abi.vstringLength));
							readUCS2(bytes, length);
						};
						v = VString(str, p);
					case "hl.types.ArrayObj":
						var length = readI32(p.offset(objectFieldOffset(o, "length", abi.vobjSize)));
						var nativeArray =
							readPointer(p.offset(objectFieldOffset(o, "array", abi.vobjSize + align.ptr)));
						var type = readType(nativeArray.offset(abi.varrayAt));
						var elements = arrayElements(nativeArray);
						v = VArray(type, length, function(i) return readVal(elements.offset(i * align.ptr), type), p);
					case "hl.types.ArrayBytes_Int":
						v = makeArrayBytes(p, o, HI32);
					case "hl.types.ArrayBytes_Float":
						v = makeArrayBytes(p, o, HF64);
					case "hl.types.ArrayBytes_hl_F32":
						v = makeArrayBytes(p, o, HF32);
					case "hl.types.ArrayBytes_hl_UI16":
						v = makeArrayBytes(p, o, HUi16);
					case "hl.types.ArrayBytes_hl_UI8":
						v = makeArrayBytes(p, o, HUi8);
					case "hl.types.ArrayBytes_hl_I64":
						v = makeArrayBytes(p, o, HI64);
					case "hl.types.ArrayBytes_hl_GUID":
						v = makeArrayBytes(p, o, HGUID);
					case "hl.types.ArrayDyn":
						// hide implementation details, substitute underlying array
						var array = readField(new Value(v, t), "array");
						if (array != null) v = array.v;
					case "haxe.ds.StringMap":
						v = makeMap(readPointer(p.offset(objectFieldOffset(o, "h", abi.vobjSize))), HBytes);
					case "haxe.ds.IntMap":
						v = makeMap(readPointer(p.offset(objectFieldOffset(o, "h", abi.vobjSize))), HI32);
					case "haxe.ds.ObjectMap":
						v = makeMap(readPointer(p.offset(objectFieldOffset(o, "h", abi.vobjSize))), HDyn);
					case "haxe.io.Bytes":
						var length = readI32(p.offset(objectFieldOffset(o, "length", abi.vobjSize)));
						var bytes = readPointer(p.offset(objectFieldOffset(o, "b", abi.vobjSize + align.ptr)));
						v = VBytes(length, function(i) return readMem(bytes.offset(i), 1).getUI8(0), p);
					default:
				}
			case HVirtual(_):
				var v = readPointer(p.offset(abi.vvirtualValue));
				if (!v.isNull())
					return valueCast(v, HDyn);
			case HDyn:
				t = readType(p);
				if (t.isDynamic())
					return valueCast(p, t);
				v = readVal(p.offset(abi.vdynamicValue), t).v;
			case HNull(t):
				v = readVal(p.offset(abi.vdynamicValue), t).v;
			case HRef(t):
				v = readVal(p, t).v;
			case HFun(_):
				var funPtr = readPointer(p.offset(abi.vclosureFun));
				var hasValue = readI32(p.offset(abi.vclosureHasValue));
				var fidx = jit.functionFromAddr(funPtr);
				var fval = fidx == null ? FUnknown(funPtr) : FIndex(fidx, funPtr);
				if (hasValue == 1) {
					var value = readVal(p.offset(abi.vclosureValue), HDyn);
					v = VClosure(fval, value, p);
				} else
					v = VFunction(fval, p);
			case HType:
				v = VType(readType(p, true));
			case HBytes:
				v = VBytes(-1, function(i) return readByte(p.offset(i)), p);
			case HEnum(e):
				var index = readI32(p.offset(abi.venumIndex));
				var c = module.getEnumProto(e)[index];
				v = VEnum(c.name, [for (a in c.params) readVal(p.offset(a.offset), a.t)], p);
			case HAbstract("hl_int64_map"):
				v = makeMap(p, HI64);
			case HArray:
				// hl.NativeArray
				var type = readType(p.offset(abi.varrayAt));
				var length = readI32(p.offset(abi.varrayLength));
				var size = align.typeSize(type);
				var elements = arrayElements(p);
				v = VArray(type, length, function(i) return readVal(elements.offset(i * size), type), p);
			default:
		}
		return new Value(v, t);
	}

	/** Where the elements of the NativeArray at `array` are: past the type word of the block its `data` points to (`hl_aptr`). **/
	function arrayElements(array:Pointer):Pointer
		return readPointer(array.offset(abi.varrayData)).offset(abi.ptr);

	function makeArrayBytes(p:Pointer, o:ObjPrototype, t:HLType):ValueRepr {
		var length = readI32(p.offset(objectFieldOffset(o, "length", abi.vobjSize)));
		var bytes = readPointer(p.offset(objectFieldOffset(o, "bytes", abi.vobjSize + align.ptr)));
		var size = align.typeSize(t);
		return VArray(t, length, function(i) return readVal(bytes.offset(i * size), t), p);
	}

	public function makeMap(p:Pointer, tkey:HLType):ValueRepr {
		var isV13 = jit.hlVersion >= 1.13;
		var cells = readPointer(p);
		var nexts = isV13 ? readPointer(p.offset(align.ptr)) : Pointer.NULL;
		var offset = isV13 ? align.ptr * 2 : align.ptr;
		var entries = readPointer(p.offset(offset));
		var values = readPointer(p.offset(offset + align.ptr));
		var freelist_size = align.ptr + 4 + 4;
		var pos = offset + align.ptr * 2 + freelist_size;
		var ncells = readI32(p.offset(pos));
		var nentries = readI32(p.offset(pos + 4));
		var maxEntries = readI32(p.offset(pos + 8));
		var keyInValue;
		var valuePos, keyStride, valueStride, keyPadding = 0;
		switch (tkey) {
			case HBytes:
				keyInValue = true;
				valuePos = align.ptr;
				keyStride = isV13 ? 4 : 8;
				valueStride = align.ptr * 2;
			case HI32:
				keyInValue = false;
				valuePos = 0;
				keyStride = isV13 ? 4 : 8;
				valueStride = align.ptr;
			case HDyn:
				keyInValue = true;
				valuePos = align.ptr;
				keyStride = isV13 ? 0 : 4;
				valueStride = align.ptr * 2;
			case HI64:
				keyInValue = false;
				valuePos = 0;
				keyStride = isV13 ? 8 : 16;
				keyPadding = 4;
				valueStride = align.ptr;
			default:
				throw new Exception("Unsupported map " + tkey.toString());
		}

		var isSmall = isV13 && maxEntries < 128;

		var content:Array<{key:Value, value:Value}> = [];
		var curCell = 0;

		function fetch(k:Int):{key:Value, value:Value} {
			while (content.length <= k) {
				if (curCell == ncells) throw new Exception("assert");
				var c = isSmall ? readByte(cells.offset(curCell++)) : readI32(cells.offset((curCell++) << 2));
				while (c >= 0) {
					if (isSmall && c == 255)
						break;
					var value = readVal(values.offset(c * valueStride + valuePos), HDyn);
					var keyPtr = keyInValue ? values.offset(c * valueStride) : entries.offset(c * keyStride);
					var key:Value = switch (tkey) {
						case HBytes:
							new Value(VString(readUCSBytes(readPointer(keyPtr)), null), t_string);
						case HI32:
							new Value(VInt(readI32(keyPtr)), HI32);
						case HI64:
							new Value(VInt64(readI64(keyPtr)), HI64);
						case HDyn:
							readVal(keyPtr, HDyn);
						default:
							throw new Exception("Unsupported map " + tkey.toString());
					}
					content.push({key: key, value: value});
					if (isV13)
						c = isSmall ? readByte(nexts.offset(c)) : readI32(nexts.offset(c << 2));
					else
						c = readI32(entries.offset(c * keyStride + keyStride - 4 - keyPadding));
				}
			}
			return content[k];
		}

		function getKey(k:Int):Value return k < 0 || k >= nentries ? new Value(VUndef, tkey) : fetch(k).key;
		function getValue(k:Int):Value return k < 0 || k >= nentries ? new Value(VUndef, HDyn) : fetch(k).value;

		return VMap(tkey == HBytes ? t_string : tkey, nentries, getKey, getValue, p);
	}

	function makeValueWithHint(v:Value):Value {
		switch ([v.v, v.t, v.hint]) {
			case [VPointer(p), HAbstract("hl_carray"), HCArray(t, size, pos)]:
				// hl.CArray
				final at = module.resolveType(t) ?? throw new Exception("assert: invalid CArray t");
				var mproto = switch (at) {
					case HObj(o): module.getObjectProto(o, false);
					case HStruct(o): module.getObjectProto(o, true);
					default: throw new Exception("assert: invalid CArray t");
				}
				if (pos != null) {
					var index = evalInt(pos);
					if (index < 0)
						throw new Exception("assert: invalid CArray index " + index);
					return convertVal(p.offset(mproto.size * index), at);
				} else if (size != null) {
					var length = evalInt(size);
					if (length < 0)
						throw new Exception("assert: invalid CArray size " + size);
					var varr = VArray(at, length, function(i) return convertVal(p.offset(mproto.size * i), at), null);
					return new Value(varr, v.t);
				} else {
					throw new Exception("Missing CArray size or pos");
				}
			case [VBytes(length, read, _), _, HArray(t, size, pos)]:
				// haxe.io.Bytes and hl.Bytes, the latter with length < 0
				var tsize = align.typeSize(t);
				if (pos != null) {
					var pos = evalInt(pos);
					return readBytesAt(length, read, t, pos * tsize);
				}
				var alen;
				if (size != null)
					alen = evalInt(size);
				else if (length >= 0)
					alen = (length / tsize).toInt();
				else
					throw new Exception("Missing Array size or pos");
				var varr = VArray(t, alen, function(i) return readBytesAt(length, read, t, i * tsize), null);
				return new Value(varr, v.t);
			default:
		}
		return v;
	}

	public function getFields(v:Value):Null<Array<String>> {
		var ptr = switch (v.v) {
			case VPointer(p): p;
			case VEnum(_, values, _):
				// only list the pointer fields (others are displayed in enum anyway)
				return [for (i in 0...values.length) if (values[i].t.isPtr()) "$" + i];
			case VInlined(fields):
				return [for (f in fields) f.name];
			case VString(_, _) | VArray(_, _, _, _) | VMap(_, _, _, _, _) | VBytes(_, _, _):
				return [];
			default:
				return null;
		}
		switch (v.t) {
			case HObj(o), HStruct(o):
				function getRec(o:editor.debug.bytecode.Data.ObjPrototype) {
					var fields = o.tsuper == null ? [] : getRec(switch (o.tsuper) {
						case HObj(o), HStruct(o): o;
						default: throw new Exception("assert");
					});
					for (f in o.fields)
						if (f.name != "")
							fields.push(f.name);
					return fields;
				}
				return getRec(o);
			case HVirtual(fields):
				return [for (f in fields) f.name];
			case HDynObj:
				var lookup = readPointer(ptr.offset(abi.vdynobjLookup));
				var nfields = readI32(ptr.offset(abi.vdynobjNfields));
				var fields:Array<{index:Int, name:String}> = [];
				var hasIndex = false;
				for (i in 0...nfields) {
					var l = lookup.offset(i * abi.hlFieldLookupSize);
					var h = readI32(l.offset(abi.hlFieldLookupHashedName)); // hashed_name
					var index = readI32(l.offset(abi.hlFieldLookupFieldIndex)) >>> HlRuntimeAbi.DYNOBJ_INDEX_SHIFT;
					if (index > 0)
						hasIndex = true;
					var name = module.reverseHash(h);
					if (name == null) name = HASH_PREFIX + h;
					fields.push({index: index, name: name});
				}
				if (hasIndex) fields.sort((a, b) -> a.index - b.index); // in the order they were added
				return [for (f in fields) f.name];
			default:
				return null;
		}
	}

	public function readField(v:Value, name:String):Null<Value> {
		switch (v.v) {
			case VEnum(_, values, _) if (name.startsWith("$")):
				var index = NumberText.parseIntPrefix(name.removePrefix("$"));
				return index == null || index < 0 || index >= values.length ? null : values[index];
			case VMap(t, len, readKey, readValue, _) if (name.startsWith("$")):
				var i = NumberText.parseIntPrefix(name.removePrefix("$"));
				if (i == null) return null;
				var key = readKey(i);
				var value = readValue(i);
				return i < 0 || i >= len ? new Value(VUndef, t) : new Value(VMapPair(key, value), t);
			case VMapPair(key, _) if (name == "$key"):
				return key;
			case VMapPair(_, value) if (name == "$value"):
				return value;
			case VBytes(length, _, _) if (name == "length" && length >= 0):
				return new Value(VInt(length), HI32);
			default:
		}
		var a = readFieldAddress(v, name);
		return fetchAddr(a);
	}

	public function fetch(addr:Null<Debugger.Address>):Null<Value> {
		return fetchAddr(addr == null ? ANone : AAddr(addr.ptr, addr.t));
	}

	function fetchAddr(addr:VarAddress):Null<Value> {
		switch (addr) {
			case ANone:
				return null;
			case AUndef(t):
				return new Value(VUndef, t);
			case AOverwritten(t):
				return new Value(VOverwritten, t);
			case AAddr(ptr, t):
				return readVal(ptr, t);
			case ANative(r, t):
				return convertVal(readNatReg(r), t);
			case AMethod(v, p, t):
				var fidx = jit.functionFromAddr(p);
				var fval = fidx == null ? FUnknown(p) : FIndex(fidx, p);
				return new Value(VMethod(fval, v, p), t);
			case AEvaled(v):
				return v;
			case AInlined(fields):
				return new Value(VInlined(fields), inlinedType(fields));
		}
	}

	function addrType(a:VarAddress):HLType {
		return switch (a) {
			case ANone: HDyn;
			case AUndef(t), AOverwritten(t), AAddr(_, t), AMethod(_, _, t), ANative(_, t): t;
			case AEvaled(v): v.t;
			case AInlined(fields): inlinedType(fields);
		}
	}

	function inlinedType(fields:Array<InlinedField>):HLType {
		return HVirtual([for (f in fields) {name: f.name, t: addrType(f.addr)}]);
	}

	public function readFieldAddress(v:Value, name:String):VarAddress {
		var ptr = switch (v.v) {
			case VUndef, VNull: null;
			case VPointer(p): p;
			case VArray(_, _, _, p): p;
			case VString(_, p): p;
			case VMap(_, _, _, _, p): p;
			case VInlined(fields):
				for (f in fields)
					if (f.name == name)
						return f.addr;
				return ANone;
			default:
				return ANone;
		}
		switch (v.t) {
			case HObj(o), HStruct(o):
				var p = module.getObjectProto(o, v.t.match(HStruct(_)));
				var f = p.fields.get(name);
				if (f != null) {
					var offset = f.offset;
					return ptr == null ? AUndef(f.t) : AAddr(ptr.offset(offset), f.t);
				}
				var f = p.methods.get(name);
				if (f != null) {
					if (ptr == null)
						return AUndef(f.t);
					// HMethod
					var vt = readPointer(ptr);
					var vobj = readPointer(vt.offset(abi.hlTypePayload));
					var vrt = readPointer(vobj.offset(abi.hlTypeObjRt));
					var vmethods = readPointer(vrt.offset(abi.hlRuntimeObjMethods));
					return AMethod(v, readPointer(vmethods.offset(f.index * align.ptr)), f.t);
				}
				var f = p.methods.get("get_" + name);
				if (f != null) {
					if (ptr == null)
						return AUndef(f.t);
					if (!allowEvalGetters)
						throw new Exception("Eval not allowed get_" + name + "()");
					var f = readFieldAddress(v, "get_" + name);
					switch (f) {
						case AMethod(obj, ptr, HFun(ft)) if (ft.args.length == 1):
							if (Debugger.DEBUG || printEvalCall)
								trace("EVAL " + valueStr(v) + ".get_" + name + "()");
							return AEvaled(evalCall(new Value(VMethod(FUnknown(ptr), obj, ptr), HFun(ft)), [obj]));
						default:
					}
				}
				// Construct VEnum if try access with class.name and no params
				var ep = module.resolveEnum(o.name.split("$").join(""));
				if (ep != null)
					for (c in ep.constructs) {
						if (c.name == name) {
							return AEvaled(new Value(VEnum(name, [for (_ in c.params) new Value(VNull, HDyn)],
								Pointer.make(0, 0)), HEnum(ep)));
						}
					}
				return ANone;
			case HVirtual(fl):
				for (i in 0...fl.length)
					if (fl[i].name == name) {
						var t = fl[i].t;
						if (ptr == null)
							return AUndef(t);
						var addr = readPointer(ptr.offset(abi.vvirtualFieldOffset(i)));
						if (!addr.isNull())
							return AAddr(addr, t);
					}
				if (ptr == null)
					return ANone;
				var realValue = readPointer(ptr.offset(abi.vvirtualValue));
				if (realValue.isNull())
					return ANone;
				return readFieldAddress(new Value(VPointer(realValue), HDyn), name);
			case HDynObj:
				if (ptr == null)
					return AUndef(HDyn);
				var lookup = readPointer(ptr.offset(abi.vdynobjLookup));
				var raw_data = readPointer(ptr.offset(abi.vdynobjRawData));
				var values = readPointer(ptr.offset(abi.vdynobjValues));
				var nfields = readI32(ptr.offset(abi.vdynobjNfields));
				// lookup, similar to hl_lookup_find
				var hash = name.startsWith(HASH_PREFIX) ? NumberText.parseIntPrefix(name.removePrefix(HASH_PREFIX))
					?? 0 : name.hash();
				var min = 0;
				var max = nfields;
				while (min < max) {
					var mid = (min + max) >> 1;
					var lid = lookup.offset(mid * abi.hlFieldLookupSize);
					var h = readI32(lid.offset(abi.hlFieldLookupHashedName)); // hashed_name
					if (h < hash)
						min = mid + 1;
					else if (h > hash)
						max = mid;
					else {
						var t = readType(lid);
						var offset = readI32(lid.offset(abi.hlFieldLookupFieldIndex)) & HlRuntimeAbi.DYNOBJ_INDEX_MASK;
						return AAddr(t.isPtr() ? values.offset(offset * align.ptr) : raw_data.offset(offset), t);
					}
				}
				return ANone;
			case HDyn:
				if (ptr == null)
					return AUndef(HDyn);
				return readFieldAddress(new Value(v.v, readType(ptr)), name);
			default:
				return ANone;
		}
	}

	public function readPointer(p:Pointer):Pointer {
		if (align.is64) {
			var m = readMem(p, 8);
			return m.getPointer(0, align);
		}
		return Pointer.make(readI32(p), 0);
	}

	public function writePointer(p:Pointer, v:Pointer) {
		if (align.is64) {
			var buf = new Buffer(8);
			buf.setPointer(0, v, align);
			writeMem(p, buf, 8);
		} else
			writeI32(p, v.toInt());
	}

	public function readMem(p:Pointer, size:Int):Buffer {
		var b = new Buffer(size);
		if (!api.read(p, b, size))
			throw new Exception("Failed to read @" + p.toString() + ":" + size);
		return b;
	}

	function readUCS2(ptr:Pointer, length:Int) {
		var mem = readMem(ptr, (length + 1) << 1);
		return mem.readStringUCS2(0, length);
	}

	function readUTF8(ptr:Pointer, byteLength:Int) {
		if (byteLength <= 0)
			return "";
		var mem = readMem(ptr, byteLength);
		var bytes = std.bytes.Bytes.alloc(byteLength);
		for (i in 0...byteLength)
			bytes.set(i, mem.getUI8(i));
		return bytes.getString(0, byteLength);
	}

	public function readUCSBytes(ptr:Pointer) {
		var len = 0;
		while (true) {
			var v = readI32(ptr.offset(len << 1));
			var low = v & 0xFFFF;
			var high = v >>> 16;
			if (low == 0) break;
			len++;
			if (high == 0) break;
			len++;
		}
		return readUCS2(ptr, len);
	}

	public function readByte(p:Pointer) {
		return readMem(p, 1).getUI8(0);
	}

	public function readI32(p:Pointer) {
		return readMem(p, 4).getI32(0);
	}

	public function readI64(p:Pointer) {
		var mem = readMem(p, 8);
		return std.Int64.make(mem.getI32(4), mem.getI32(0));
	}

	public function writeI32(p:Pointer, v:Int) {
		var buf = new Buffer(4);
		buf.setI32(0, v);
		writeMem(p, buf, 4);
	}

	public function writeF64(p:Pointer, v:Float) {
		var buf = new Buffer(8);
		buf.setF64(0, v);
		writeMem(p, buf, 8);
	}

	function writeMem(p:Pointer, b:Buffer, size:Int) {
		if (!api.write(p, b, size))
			throw new Exception("Failed to write @" + p.toString() + ":" + size);
	}

	function readType(p:Pointer, direct = false):HLType {
		if (!direct)
			p = readPointer(p);
		switch (readI32(p)) {
			case 0:
				return HVoid;
			case 1:
				return HUi8;
			case 2:
				return HUi16;
			case 3:
				return HI32;
			case 4:
				return HI64;
			case 5:
				return HF32;
			case 6:
				return HF64;
			case 7:
				return HBool;
			case 8:
				return HBytes;
			case 9:
				return HDyn;
			case 10:
				var t = typeFromAddr(p);
				if (t != null)
					return t;
				// vclosure !
				var tfun = readPointer(p.offset(abi.hlTypePayload));
				var pparent = tfun.offset(abi.hlTypeFunParent);
				if (p.i64 == readPointer(pparent).i64)
					return HFun({args: [], ret: HDyn}); // varargs !
				var tparent = readType(pparent);
				return switch (tparent) {
					case HFun(f): var args = f.args.copy();
						args.shift();
						HFun({args: args, ret: f.ret});
					default: throw new Exception("assert");
				}
			case 12:
				return HArray;
			case 13:
				return HType;
			case 14:
				return HRef(readType(p.offset(abi.hlTypePayload)));
			case 16:
				return HDynObj;
			case 11, 15, 17, 18, 21:
				// HObj, HVirtual, HAbstract, HEnum, HStruct
				return typeFromAddr(p) ?? throw new Exception("Unknown type @" + p.toString());
			case 19:
				return HNull(readType(p.offset(abi.hlTypePayload)));
			case 23:
				return HGUID;
			case x:
				throw new Exception("Unknown type #" + x);
		}
	}

	inline function typeStructSize() {
		return abi.hlTypeSize;
	}

	function typeFromAddr(p:Pointer):Null<HLType> {
		var tid = (p.sub(jit.allTypes) / typeStructSize()).toInt(), types = module.code.types;
		return tid < 0 || tid >= types.length ? null : types[tid];
	}

	function getGuidName(i64:Int64):Null<String> {
		var guidNames = this.guidNames;
		if (guidNames == null) {
			this.guidNames = guidNames = new Map();
			if (jit.hlVersion >= 1.15) {
				var pmap = readPointer(jit.threads.offset(abi.threadsInfoGuidMap));
				if (!pmap.isNull()) {
					var m = makeMap(pmap, HI64);
					switch (m) {
						case VMap(_, nkeys, readKey, readValue, _):
							for (n in 0...nkeys) {
								var k = readKey(n);
								var v = readValue(n);
								switch ([k.v, v.v]) {
									case [VInt64(ki64), VBytes(_, _, vp)] if (vp != null && v.t.match(HBytes)):
										guidNames.set(ki64, readUCSBytes(vp));
									default:
								}
							}
						default: throw new Exception("assert");
					}
				}
			}
		}
		return guidNames.get(i64);
	}

}
