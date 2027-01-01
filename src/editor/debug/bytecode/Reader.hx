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
	var args1:Array<Dynamic>;
	var args2:Array<Dynamic>;
	var args3:Array<Dynamic>;
	var args4:Array<Dynamic>;
	var readCode:Bool;

	public function new(input:BytesReader, readCode = true) {
		i = input;
		this.readCode = readCode;
		args1 = [0];
		args2 = [0, 0];
		args3 = [0, 0, 0];
		args4 = [0, 0, 0, 0];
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

	/** The opcode `op` of `args`, which `readOp` read: the list of a call's registers or a switch's cases is never null. */
	@:noWarning("dynamic-non-null")
	static function opcode(op:Int, args:Array<Dynamic>):Opcode
		return runtime.EnumOf.createEnumIndex(Opcode, op, args);

	static function opcodeName(op:Int):String {
		var opcodes:Enum<Opcode> = Opcode;
		return opcodes.cases()[op];
	}

	/** The next opcode, as the HLB format writes it: a debugger also reads a patched function's from the VM. **/
	public function readOp():Opcode {
		var op = _read();
		var args = OP_ARGS[op];
		switch (args) {
			case -1:
				switch (op) {
					case 29, 30, 31, 32, 90:
						args3[0] = index();
						args3[1] = index();
						args3[2] = [for (_ in 0...uindex()) index()];
						return opcode(op, args3);
					case 70:
						// OSwitch
						args3[0] = uindex();
						args3[1] = [for (_ in 0...uindex()) uindex()];
						args3[2] = uindex();
						return opcode(op, args3);
					default:
						throw new Exception("Don't know how to handle opcode " + op + "("
							+ opcodeName(op) + ")");
				}
			case 1:
				args1[0] = index();
				return opcode(op, args1);
			case 2:
				args2[0] = index();
				args2[1] = index();
				return opcode(op, args2);
			case 3:
				args3[0] = index();
				args3[1] = index();
				args3[2] = index();
				return opcode(op, args3);
			case 4:
				args4[0] = index();
				args4[1] = index();
				args4[2] = index();
				args4[3] = index();
				return opcode(op, args4);
			default:
				return opcode(op, [for (_ in 0...args) index()]);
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
	];

}
