package editor.debug.bytecode;
import editor.debug.bytecode.Data;
import std.bytes.BytesReader;

class Reader {

	var version:Int = 0;
	final i:BytesReader;
	var strings:Array<String> = [];
	var types:Array<HLType> = [];
	var debugFiles:Array<String> = [];
	var hasDebug:Bool = false;
	/** The operands of the opcode being read, before it is built from them. **/
	var operands:Array<Int> = [0, 0, 0, 0, 0, 0];
	var readCode:Bool;

	public function new(input:BytesReader, readCode = true) {
		i = input;
		this.readCode = readCode;
	}

	inline function _read() {
		return i.readUInt8();
	}

	function index() {
		var b = _read();
		if ((b & 0x80) == 0)
			return b & 0x7F;
		if ((b & 0x40) == 0) {
			var v = _read() | ((b & 31) << 8);
			return (b & 0x20) == 0 ? v : -v;
		}
		var c = _read();
		var d = _read();
		var e = _read();
		var v = ((b & 31) << 24) | (c << 16) | (d << 8) | e;
		return (b & 0x20) == 0 ? v : -v;
	}

	function uindex() {
		var v = index();
		if (v < 0) throw new Exception("Expected uindex but got " + v);
		return v;
	}

	function readStrings(n:Int):Array<String> {
		var size = i.readInt32();
		var data = i.readBytes(size);
		var out = [];
		var pos = 0;
		for (_ in 0...n) {
			var sz = uindex();
			var str = data.getString(pos, sz);
			pos += sz + 1;
			out.push(str);
		}
		return out;
	}

	function getString() {
		var i = index();
		if (i < 0 || i >= strings.length) throw new Exception("No string @" + i);
		return strings[i];
	}

	function getType():HLType {
		var i = index();
		if (i < 0 || i >= types.length) throw new Exception("No type @" + i);
		return types[i];
	}

	function readType():HLType {
		switch (_read()) {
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
				return HFun({args: [for (_ in 0..._read()) HAt(uindex())], ret: HAt(uindex())});
			case 11:
				return HObj(readProto());
			case 12:
				return HArray;
			case 13:
				return HType;
			case 14:
				return HRef(getType());
			case 15:
				if (version >= 8) getString();
				return HVirtual([for (_ in 0...uindex()) {name: getString(), t: HAt(uindex())}]);
			case 16:
				return HDynObj;
			case 17:
				return HAbstract(getString());
			case 18:
				var name:Null<String> = getString();
				var global = uindex() - 1;
				var constructs = [for (_ in 0...uindex()) {
					name: getString(),
					params: [for (_ in 0...uindex()) HAt(uindex())]
				}];
				if (name == strings[0] && constructs.length == 1 && constructs[0].name == strings[0]) {
					// fake enum (closure context)
					name = null;
					constructs[0].name = "";
				}
				return HEnum({
					name: name,
					globalValue: global < 0 ? null : global,
					constructs: constructs
				});
			case 19:
				return HNull(getType());
			case 20:
				return HMethod({args: [for (_ in 0..._read()) HAt(uindex())], ret: HAt(uindex())});
			case 21:
				return HStruct(readProto());
			case 22:
				return HPacked({v: HAt(uindex())});
			case 23:
				return HGUID;
			case 24:
				uindex();
				for (_ in 0...uindex()) uindex();
				return HI32;
			case x:
				throw new Exception("Unsupported type value " + x);
		}
	}

	function readProto():ObjPrototype {
		var name = getString();
		// HLB 10 gives each object and struct type its class id, which nothing here reads.
		if (version >= 10) index();
		var sup = index();
		var global = uindex() - 1;
		var nfields = uindex();
		var nproto = uindex();
		var nbindings = uindex();
		// HLB 11 lists the interfaces each object and struct type implements, which nothing here reads.
		var ninterfaces = version >= 11 ? uindex() : 0;
		var fields = [for (_ in 0...nfields) {name: getString(), t: HAt(uindex())}];
		var proto = [for (_ in 0...nproto) {name: getString(), findex: uindex(), pindex: index()}];
		var bindings = [for (_ in 0...nbindings) {fid: uindex(), mid: uindex()}];
		for (_ in 0...ninterfaces) uindex();
		return {
			name: name,
			tsuper: sup < 0 ? null : HAt(sup),
			fields: fields,
			proto: proto,
			bindings: bindings,
			globalValue: global < 0 ? null : global
		};
	}

	function fixType(t:HLType) {
		switch (t) {
			case HAt(i):
				return types[i];
			default:
				return t;
		}
	}

	function readFunction():HLFunction {
		var t = getType();
		var idx = uindex();
		var nregs = uindex();
		var nops = uindex();
		return {
			t: t,
			findex: idx,
			regs: [for (_ in 0...nregs) getType()],
			ops: readCode ? [for (_ in 0...nops) readOp()] : skipOps(nops),
			debug: readDebug(nops),
			assigns: hasDebug && version >= 3 ? [for (_ in 0...uindex()) {
				varName: uindex(),
				position: index() - 1,
				scopeEnd: version >= 6 ? index() - 1 : -1
			}] : []
		};
	}

	function skipOps(nops:Int):Array<Opcode> {
		for (_ in 0...nops) {
			var op = _read();
			var args = OP_ARGS[op];
			if (args < 0) {
				switch (op) {
					case 29, 30, 31, 32, 90:
						index();
						index();
						for (_ in 0...uindex()) index();
					case 70:
						// OSwitch
						uindex();
						for (_ in 0...uindex()) uindex();
						uindex();
					default:
						throw new Exception("Don't know how to handle opcode " + op + "("
							+ opcodeName(op) + ")");
				}
			} else {
				for (_ in 0...args)
					index();
			}
		}
		return [];
	}

	/** The opcode `op` of the operands `readOp` read: `list` is a call's registers or a switch's cases. */
	static function opcode(op:Int, args:Array<Int>, list:Array<Int>):Opcode
		return switch (op) {
			case 0: OMov(args[0], args[1]);
			case 1: OInt(args[0], args[1]);
			case 2: OFloat(args[0], args[1]);
			case 3: OBool(args[0], args[1] != 0);
			case 4: OBytes(args[0], args[1]);
			case 5: OString(args[0], args[1]);
			case 6: ONull(args[0]);
			case 7: OAdd(args[0], args[1], args[2]);
			case 8: OSub(args[0], args[1], args[2]);
			case 9: OMul(args[0], args[1], args[2]);
			case 10: OSDiv(args[0], args[1], args[2]);
			case 11: OUDiv(args[0], args[1], args[2]);
			case 12: OSMod(args[0], args[1], args[2]);
			case 13: OUMod(args[0], args[1], args[2]);
			case 14: OShl(args[0], args[1], args[2]);
			case 15: OSShr(args[0], args[1], args[2]);
			case 16: OUShr(args[0], args[1], args[2]);
			case 17: OAnd(args[0], args[1], args[2]);
			case 18: OOr(args[0], args[1], args[2]);
			case 19: OXor(args[0], args[1], args[2]);
			case 20: ONeg(args[0], args[1]);
			case 21: ONot(args[0], args[1]);
			case 22: OIncr(args[0]);
			case 23: ODecr(args[0]);
			case 24: OCall0(args[0], args[1]);
			case 25: OCall1(args[0], args[1], args[2]);
			case 26: OCall2(args[0], args[1], args[2], args[3]);
			case 27: OCall3(args[0], args[1], args[2], args[3], args[4]);
			case 28: OCall4(args[0], args[1], args[2], args[3], args[4], args[5]);
			case 29: OCallN(args[0], args[1], list);
			case 30: OCallMethod(args[0], args[1], list);
			case 31: OCallThis(args[0], args[1], list);
			case 32: OCallClosure(args[0], args[1], list);
			case 33: OStaticClosure(args[0], args[1]);
			case 34: OInstanceClosure(args[0], args[1], args[2]);
			case 35: OVirtualClosure(args[0], args[1], args[2]);
			case 36: OGetGlobal(args[0], args[1]);
			case 37: OSetGlobal(args[0], args[1]);
			case 38: OField(args[0], args[1], args[2]);
			case 39: OSetField(args[0], args[1], args[2]);
			case 40: OGetThis(args[0], args[1]);
			case 41: OSetThis(args[0], args[1]);
			case 42: ODynGet(args[0], args[1], args[2]);
			case 43: ODynSet(args[0], args[1], args[2]);
			case 44: OJTrue(args[0], args[1]);
			case 45: OJFalse(args[0], args[1]);
			case 46: OJNull(args[0], args[1]);
			case 47: OJNotNull(args[0], args[1]);
			case 48: OJSLt(args[0], args[1], args[2]);
			case 49: OJSGte(args[0], args[1], args[2]);
			case 50: OJSGt(args[0], args[1], args[2]);
			case 51: OJSLte(args[0], args[1], args[2]);
			case 52: OJULt(args[0], args[1], args[2]);
			case 53: OJUGte(args[0], args[1], args[2]);
			case 54: OJNotLt(args[0], args[1], args[2]);
			case 55: OJNotGte(args[0], args[1], args[2]);
			case 56: OJEq(args[0], args[1], args[2]);
			case 57: OJNotEq(args[0], args[1], args[2]);
			case 58: OJAlways(args[0]);
			case 59: OToDyn(args[0], args[1]);
			case 60: OToSFloat(args[0], args[1]);
			case 61: OToUFloat(args[0], args[1]);
			case 62: OToInt(args[0], args[1]);
			case 63: OSafeCast(args[0], args[1]);
			case 64: OUnsafeCast(args[0], args[1]);
			case 65: OToVirtual(args[0], args[1]);
			case 66: OLabel;
			case 67: ORet(args[0]);
			case 68: OThrow(args[0]);
			case 69: ORethrow(args[0]);
			case 70: OSwitch(args[0], list, args[2]);
			case 71: ONullCheck(args[0]);
			case 72: OTrap(args[0], args[1]);
			case 73: OEndTrap(args[0] != 0);
			case 74: OGetUI8(args[0], args[1], args[2]);
			case 75: OGetUI16(args[0], args[1], args[2]);
			case 76: OGetMem(args[0], args[1], args[2]);
			case 77: OGetArray(args[0], args[1], args[2]);
			case 78: OSetUI8(args[0], args[1], args[2]);
			case 79: OSetUI16(args[0], args[1], args[2]);
			case 80: OSetMem(args[0], args[1], args[2]);
			case 81: OSetArray(args[0], args[1], args[2]);
			case 82: ONew(args[0]);
			case 83: OArraySize(args[0], args[1]);
			case 84: OType(args[0], args[1]);
			case 85: OGetType(args[0], args[1]);
			case 86: OGetTID(args[0], args[1]);
			case 87: ORef(args[0], args[1]);
			case 88: OUnref(args[0], args[1]);
			case 89: OSetref(args[0], args[1]);
			case 90: OMakeEnum(args[0], args[1], list);
			case 91: OEnumAlloc(args[0], args[1]);
			case 92: OEnumIndex(args[0], args[1]);
			case 93: OEnumField(args[0], args[1], args[2], args[3]);
			case 94: OSetEnumField(args[0], args[1], args[2]);
			case 95: OAssert;
			case 96: ORefData(args[0], args[1]);
			case 97: ORefOffset(args[0], args[1], args[2]);
			case 98: ONop;
			case 99: OPrefetch(args[0], args[1], args[2]);
			// the format writes the register as `RegOpt` holds it
			case 100: OAsm(args[0], args[1], new RegOpt(args[2] == 0 ? null : args[2] - 1));
			case 101: OCatch(args[0]);
			case 102: OCleanupTrap(args[0], args[1]);
			case 103: OEndCleanupTrap(args[0] != 0);
			case 104: OStackArea(args[0], args[1]);
			case 105: OStructGet(args[0], args[1], args[2], args[3], args[4], args[5]);
			case 106: OStructSet(args[0], args[1], args[2], args[3], args[4], args[5]);
			case 107: OGetArrayUnchecked(args[0], args[1], args[2]);
			case 108: OSetArrayUnchecked(args[0], args[1], args[2]);
			case 109: OSelect(args[0], args[1], args[2], args[3]);
			case 110: OFloatUnary(args[0], args[1], args[2]);
			case 111: OSpanGet(args[0], args[1], args[2], args[3]);
			case 112: OBitCast(args[0], args[1]);
			case 113: OAllocArray(args[0], args[1], args[2]);
			default: throw new Exception("Unknown opcode " + op);
		}

	static function opcodeName(op:Int):String {
		var opcodes:Enum<Opcode> = Opcode;
		return opcodes.cases()[op];
	}

	/** The next opcode, as the HLB format writes it: a debugger also reads a patched function's from the VM. **/
	public function readOp():Opcode {
		var op = _read();
		var count = OP_ARGS[op];
		var args = operands;
		if (count >= 0) {
			for (k in 0...count)
				args[k] = index();
			return opcode(op, args, []);
		}
		switch (op) {
			case 29, 30, 31, 32, 90:
				// a call of any number of registers, or OMakeEnum
				args[0] = index();
				args[1] = index();
				return opcode(op, args, [for (_ in 0...uindex()) index()]);
			case 70:
				// OSwitch
				args[0] = uindex();
				var cases = [for (_ in 0...uindex()) uindex()];
				args[2] = uindex();
				return opcode(op, args, cases);
			default:
				throw new Exception("Don't know how to handle opcode " + op + "(" + opcodeName(op) + ")");
		}
	}

	function readDebug(nops:Int):Array<Int> {
		if (!hasDebug)
			return [];
		var curfile = -1, curline = 0;
		var debug = [];
		var i = 0;
		while (i < nops) {
			var c = _read();
			if ((c & 1) != 0) {
				c >>= 1;
				curfile = (c << 8) | _read();
				if (curfile >= debugFiles.length)
					throw new Exception("Invalid debug file");
			} else if ((c & 2) != 0) {
				var delta = c >> 6;
				var count = (c >> 2) & 15;
				if (i + count > nops)
					throw new Exception("Outside range");
				while (count-- > 0) {
					debug.push(curfile);
					debug.push(curline);
					i++;
				}
				curline += delta;
			} else if ((c & 4) != 0) {
				curline += c >> 3;
				debug.push(curfile);
				debug.push(curline);
				i++;
			} else {
				var b2 = _read();
				var b3 = _read();
				curline = (c >> 3) | (b2 << 5) | (b3 << 13);
				debug.push(curfile);
				debug.push(curline);
				i++;
			}
		}
		return debug;
	}

	public function read():Data {
		if (i.readString(3) != "HLB")
			throw new Exception("Invalid HL file");
		version = _read();
		if (version <= 1 || version == 9 || version > 11)
			throw new Exception("HL Version " + version + " is not supported");
		hasDebug = uindex() & 1 != 0;
		var nints = uindex();
		var nfloats = uindex();
		var nstrings = uindex();
		var nbytes = version >= 5 ? uindex() : 0;
		var ntypes = uindex();
		var nglobals = uindex();
		var nnatives = uindex();
		var nfunctions = uindex();
		var nconstants = version >= 4 ? uindex() : 0;
		var entryPoint = uindex();
		var ints = [for (_ in 0...nints) i.readInt32()];
		var floats = [for (_ in 0...nfloats) i.readFloat64()];
		strings = readStrings(nstrings);
		var bytes = std.bytes.Bytes.alloc(0), bytesPos:Array<Int> = [];
		if (version >= 5) {
			bytes = i.readBytes(i.readInt32());
			bytesPos = [for (_ in 0...nbytes) uindex()];
		}
		if (hasDebug)
			debugFiles = readStrings(uindex());
		types = [];
		for (_ in 0...ntypes)
			types.push(readType());
		for (i in 0...ntypes)
			switch (types[i]) {
				case HFun(f), HMethod(f):
					for (i in 0...f.args.length) f.args[i] = fixType(f.args[i]);
					f.ret = fixType(f.ret);
				case HObj(p), HStruct(p):
					if (p.tsuper != null) p.tsuper = fixType(p.tsuper);
					for (f in p.fields)
						f.t = fixType(f.t);
				case HVirtual(fl):
					for (f in fl)
						f.t = fixType(f.t);
				case HEnum(e):
					for (c in e.constructs)
						for (i in 0...c.params.length)
							c.params[i] = fixType(c.params[i]);
				case HPacked(t):
					t.v = fixType(t.v);
				default:
			}
		return {
			version: version,
			hasDebug: hasDebug,
			ints: ints,
			floats: floats,
			strings: strings,
			bytes: bytes,
			bytesPos: bytesPos,
			debugFiles: debugFiles,
			types: types,
			entryPoint: entryPoint,
			globals: [for (_ in 0...nglobals) getType()],
			natives: [for (_ in 0...nnatives) {lib: getString(), name: getString(), t: getType(), findex: uindex()}],
			functions: [for (_ in 0...nfunctions) readFunction()],
			constants: [for (_ in 0...nconstants) {global: uindex(), fields: [for (_ in 0...uindex()) uindex()]}]
		};
	}

	static var OP_ARGS = [
		// OMov
		2,
		2,
		2,
		2,
		2,
		2,
		1,
		// OAdd
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		// ONeg
		2,
		2,
		1,
		1,
		// OCall0
		2,
		3,
		4,
		5,
		6,
		-1,
		-1,
		-1,
		-1,
		// OStaticClosure
		2,
		3,
		3,
		// OGetGlobal
		2,
		2,
		3,
		3,
		2,
		2,
		3,
		3,
		// OJTrue
		2,
		2,
		2,
		2,
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		1,
		// OToDyn
		2,
		2,
		2,
		2,
		2,
		2,
		2,
		// OLabel
		0,
		1,
		1,
		1,
		-1,
		1,
		2,
		1,
		// OGetUI8
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		3,
		// ONew
		1,
		2,
		2,
		2,
		2,
		// ORef
		2,
		2,
		2,
		// OMakeEnum
		- 1,
		2,
		2,
		4,
		3,
		// OAssert
		0,
		2,
		3,
		0,
		3,
		3,
		1,
		2,
		1,
		// OStackArea
		2,
		// OStructGet
		6,
		6,
		// OGetArrayUnchecked, OSetArrayUnchecked, OSelect, OFloatUnary, OSpanGet, OBitCast, OAllocArray
		3,
		3,
		4,
		3,
		4,
		2,
		3,
	];

}
