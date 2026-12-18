package compiler.backend.hl;

import compiler.core.InternalError;
import compiler.ir.IrPosition;
import haxe.io.Bytes;

/**
 * HashLink debugger location corresponding exactly to one encoded opcode, counted from its anchor as an IR location is
 * (`SourceLocation`): the writer finds the file, offsets and lines in the module's sources (`HlCode.sources`), so a lowered
 * function stays valid wherever its declarations moved. It is an interned position (`IrPosition`), so an opcode's location
 * is one integer; why the compiler generated a row is no part of it, so positions that differ only in that share one. `flags`
 * is 1 for a generated row. `start` and `end` are -1 when the location has no byte range.
 */
abstract HlDebugLocation(Int) {
	/** The reason every generated location is interned with: the format records only that a row was generated. */
	public static inline final GENERATED = "debug location";

	inline function new(id:Int)
		this = id;

	inline function position():IrPosition
		return IrPosition.ofInt(this);

	/** The location of `position`, which must be located. */
	public static function of(position:IrPosition):HlDebugLocation
		return new HlDebugLocation((position.isGenerated() ? position.asGenerated(GENERATED) : position).toInt());

	public var anchor(get, never):Int;
	public var line(get, never):Int;
	public var column(get, never):Int;
	public var endLine(get, never):Int;
	public var endColumn(get, never):Int;
	public var start(get, never):Int;
	public var end(get, never):Int;
	public var flags(get, never):Int;

	/** Whether the location is text the compiler wrote, which no snapshot holds: its source hash is 0. */
	public var generatedText(get, never):Bool;

	inline function get_anchor():Int
		return position().anchor();

	inline function get_line():Int
		return position().line();

	inline function get_column():Int
		return position().column();

	inline function get_endLine():Int
		return position().endLine();

	inline function get_endColumn():Int
		return position().endColumn();

	inline function get_start():Int
		return position().start();

	inline function get_end():Int
		return position().end();

	inline function get_flags():Int
		return position().isGenerated() ? 1 : 0;

	inline function get_generatedText():Bool
		return position().generatedText();

	/** A location in a file with no declarations, by its lines as they are: what a module made without sources holds. */
	public static function inFile(path:String, line:Int, column:Int, endLine:Int, endColumn:Int, start:Int, end:Int,
			flags:Int):HlDebugLocation
		return new HlDebugLocation(IrPosition.make(true, compiler.core.SourceAnchor.file(path), start, end, line - 1,
			column,
			endLine - 1, endColumn, true, flags == 1 ? GENERATED : null).toInt());
}

/** HashLink debugger binding at an encoded opcode, or -1 for an argument. */
typedef HlDebugAssignment = {
	var name:Int;
	final position:Int;
	final scopeEnd:Int;
}

/** HashLink bytecode function after register allocation and symbol resolution. */
class HlFunction {
	public var type(default, null):Int;
	public final functionIndex:Int;
	public final registers:Array<Int>;

	/**
	 * Flat, pointer-free columnar instruction stream (`HlBody`). A function a session keeps holds it packed between builds
	 * (`pack`): reading it then decodes the same columns again, each time, so readers on several threads share nothing.
	 */
	public var body(get, never):HlBody;

	/** The columns, or null while the body is packed. */
	var columns:Null<HlBody>;

	/** The body's stored layout (`HlBody.writeTo`), LZ4-compressed when `packedSize` is not 0, once `pack` made it. */
	var packed:Null<Bytes> = null;

	var packedSize = 0;

	/** Decoded symbolic instructions (for tests and diagnostics; compiler passes read `body` directly). */
	public var opcodes(get, never):Array<HlInstruction>;

	public final debugLocations:haxe.ds.ReadOnlyArray<HlDebugLocation>;
	public final debugAssignments:haxe.ds.ReadOnlyArray<HlDebugAssignment>;

	public function new(type:Int, functionIndex:Int, registers:Array<Int>, opcodes:Null<Array<HlInstruction>>,
			?debugLocations:haxe.ds.ReadOnlyArray<HlDebugLocation>,
			?debugAssignments:haxe.ds.ReadOnlyArray<HlDebugAssignment>, ?body:HlBody) {
		this.type = type;
		this.functionIndex = functionIndex;
		this.registers = registers;
		this.columns = body != null ? body : opcodes == null ? HlBody.EMPTY : HlBody.encode(opcodes);
		this.debugLocations = if (debugLocations == null || debugLocations.length == 0)[] else debugLocations;
		this.debugAssignments = if (debugAssignments == null || debugAssignments.length == 0)[] else debugAssignments;
	}

	/** Constructs a function directly from a flat `HlBody` without allocating `HlInstruction` objects. */
	public static inline function ofBody(type:Int, functionIndex:Int, registers:Array<Int>, body:HlBody,
			?debugLocations:haxe.ds.ReadOnlyArray<HlDebugLocation>,
			?debugAssignments:haxe.ds.ReadOnlyArray<HlDebugAssignment>):HlFunction
		return new HlFunction(type, functionIndex, registers, null, debugLocations, debugAssignments, body);

	/** Updates `type` in place during Phase 2 of parallel lowering before the function is published. */
	@:allow(compiler.backend.hl.lower)
	inline function setType(next:Int):Void
		type = next;

	function get_opcodes():Array<HlInstruction>
		return body.decode();

	function get_body():HlBody {
		var held = columns;
		if (held != null)
			return held;
		var stored = packed;
		if (stored == null)
			throw new InternalError("A packed HashLink function has no body");
		var size = packedSize;
		if (size == 0)
			return HlBody.readFrom(stored, 0, stored.length, true);
		return HlBody.readFrom(portable.Lz4.decompress(stored, 0, stored.length, size), 0, size, false);
	}

	/**
	 * Holds the body packed until a build reads it again: a session keeps every function it lowered between builds, and only
	 * the few in a changed section are read again. The packed form is made once; a function whose columns a build took back
	 * (`unpack`) only lets them go.
	 */
	public function pack(scratch:HlPackScratch):Void {
		var held = columns;
		if (held == null || held.length == 0)
			return;
		if (packed == null) {
			var size = held.storedSize();
			var raw = scratch.raw(size);
			held.writeTo(raw, 0);
			var room = portable.Lz4.maxCompressedSize(size),
				target = scratch.compressed(room),
				made = portable.Lz4.compressInto(raw, size, target, portable.Lz4.FAST);
			if (made > 0 && made < size) {
				packed = target.sub(0, made);
				packedSize = size;
			} else {
				packed = raw.sub(0, size);
				packedSize = 0;
			}
		}
		columns = null;
	}

	/**
	 * Holds the columns again until the next `pack`, for a build that reads the body several times. Only the thread that owns
	 * the function for the build may call it.
	 */
	public function unpack():Void
		if (columns == null)
			columns = body;

	/**
	 * Whether a validation that keeps its marks (`HlValidator.validate` with marks) checked this function: a function never changes,
	 * so a later module that holds it is not checked for it again.
	 */
	public var validated = false;

	var distinctAnchors:Null<haxe.ds.ReadOnlyArray<Int>> = null;

	/**
	 * The anchors the debug locations count from, each once, in the order they first appear: what the files a function names
	 * and the places its encoding depends on follow from. Kept with the function, which never changes.
	 */
	public function anchors():haxe.ds.ReadOnlyArray<Int> {
		var known = distinctAnchors;
		if (known != null)
			return known;
		if (debugLocations.length == 0) {
			var empty:haxe.ds.ReadOnlyArray<Int> = [];
			distinctAnchors = empty;
			return empty;
		}
		var result:Array<Int> = [], previous = -1;
		for (location in debugLocations)
			if (location.anchor != previous) {
				previous = location.anchor;
				if (result.indexOf(previous) < 0)
					result.push(previous);
			}
		var anchored:haxe.ds.ReadOnlyArray<Int> = if (result.length == 0)[] else result;
		distinctAnchors = anchored;
		return anchored;
	}

	var textAnchors:Null<haxe.ds.ReadOnlyArray<Int>> = null;

	/** `this`, which holds `source`'s debug locations, with the anchors `source` already worked out from them. */
	public function sharingAnchors(source:HlFunction):HlFunction {
		if (debugLocations == source.debugLocations) {
			distinctAnchors = source.distinctAnchors;
			textAnchors = source.textAnchors;
		}
		return this;
	}

	/**
	 * The anchors of the debug locations whose text is the source's, not the compiler's (`HlDebugLocation.generatedText`), each
	 * once: the files whose snapshots the function's locations need. Kept with the function, so a build that keeps it does not
	 * walk its locations again.
	 */
	public function snapshotAnchors():haxe.ds.ReadOnlyArray<Int> {
		var known = textAnchors;
		if (known != null)
			return known;
		var result:Array<Int> = [], previous = -1;
		for (location in debugLocations)
			if (location.anchor != previous && !location.generatedText) {
				previous = location.anchor;
				if (result.indexOf(previous) < 0)
					result.push(previous);
			}
		var anchored:haxe.ds.ReadOnlyArray<Int> = if (result.length == 0)[] else result;
		textAnchors = anchored;
		return anchored;
	}
}

/** The buffers `HlFunction.pack` lays a body out and compresses it in, reused across functions by the one thread that packs. */
@:nullSafety(Strict)
class HlPackScratch {
	var rawBytes = Bytes.alloc(0);
	var compressedBytes = Bytes.alloc(0);

	public function new() {}

	public function raw(size:Int):Bytes {
		if (rawBytes.length < size)
			rawBytes = Bytes.alloc(size + (size >> 2));
		return rawBytes;
	}

	public function compressed(size:Int):Bytes {
		if (compressedBytes.length < size)
			compressedBytes = Bytes.alloc(size + (size >> 2));
		return compressedBytes;
	}
}

/** Symbolic HashLink instruction used before labels become relative offsets. */
enum HlInstruction {
	Move(destination:Int, source:Int);
	LoadInt(destination:Int, constant:Int);
	LoadFloat(destination:Int, constant:Int);
	LoadString(destination:Int, constant:Int);
	LoadBool(destination:Int, value:Bool);
	LoadNull(destination:Int);
	LoadType(destination:Int, type:Int);
	ToDyn(destination:Int, source:Int);

	/** OGetType: the runtime type of the object or dynamic in `source` (`void` for null). */
	GetType(destination:Int, source:Int);

	/** OGetTID: the kind of the runtime type in `source` (`hl_type.kind`), an Int. */
	GetTID(destination:Int, source:Int);
	ToSFloat(destination:Int, source:Int);
	ToInt(destination:Int, source:Int);
	SafeCast(destination:Int, source:Int);
	UnsafeCast(destination:Int, source:Int);

	/** Address of a register, valid only while its owning frame remains active. */
	Ref(destination:Int, source:Int);

	/**
	 * Bytes addressing an area of `size` bytes in the function's own frame, the same area each time the instruction runs and
	 * live until the function returns. Results come back through one (`OStackArea`); it may hold references.
	 */
	StackArea(destination:Int, size:Int);

	/**
	 * A field of a structure value (docs/design/STRUCTURE_VALUES.md; the fork's `OStructGet`): in place when `object` is exactly the
	 * record type `record`, as its field `field`; any other object, null included, through `reader` called with the object and the
	 * field's name, the string global `name`. The VM writes the test, so an access is one instruction.
	 */
	StructGet(destination:Int, object:Int, reader:Int, record:Int, field:Int, name:Int);

	/** `StructGet`'s store of `value` (`OStructSet`): through `writer`, called with the object, the name and the value. */
	StructSet(object:Int, value:Int, writer:Int, record:Int, field:Int, name:Int);

	Unref(destination:Int, reference:Int);
	Setref(reference:Int, source:Int);
	RefOffset(destination:Int, reference:Int, index:Int);
	Trap(destination:Int, target:Int, preserveExceptionStack:Bool);
	EndTrap(destination:Int, preserveExceptionStack:Bool);
	GlobalGet(destination:Int, global:Int);
	GlobalSet(global:Int, source:Int);
	Add(destination:Int, left:Int, right:Int);
	Sub(destination:Int, left:Int, right:Int);
	Mul(destination:Int, left:Int, right:Int);
	Div(destination:Int, left:Int, right:Int);
	Mod(destination:Int, left:Int, right:Int);
	BitAnd(destination:Int, left:Int, right:Int);
	BitXor(destination:Int, left:Int, right:Int);
	BitOr(destination:Int, left:Int, right:Int);
	Neg(destination:Int, source:Int);
	Not(destination:Int, source:Int);
	Incr(register:Int);
	Decr(register:Int);
	ShiftLeft(destination:Int, left:Int, right:Int);
	ShiftRight(destination:Int, left:Int, right:Int);
	UnsignedShiftRight(destination:Int, left:Int, right:Int);

	/** Division and remainder of two integers read as unsigned; the VM gives 0 for a zero divisor. */
	UnsignedDiv(destination:Int, left:Int, right:Int);

	UnsignedMod(destination:Int, left:Int, right:Int);

	/** An `I32` read as unsigned, as a float; the JIT reads an `I64` source as signed, so it takes `I32`s only. */
	ToUFloat(destination:Int, source:Int);

	Call0(destination:Int, functionIndex:Int);
	Call1(destination:Int, functionIndex:Int, argument:Int);
	Call2(destination:Int, functionIndex:Int, argument1:Int, argument2:Int);
	CallN(destination:Int, functionIndex:Int, arguments:Array<Int>);
	StaticClosure(destination:Int, functionIndex:Int);
	InstanceClosure(destination:Int, functionIndex:Int, receiver:Int);
	CallClosure(destination:Int, closure:Int, arguments:Array<Int>);
	NullCheck(register:Int);
	CallMethod(destination:Int, method:Int, arguments:Array<Int>);
	New(destination:Int, type:Int, extra:Int);
	FieldGet(destination:Int, object:Int, field:Int);
	DynGet(destination:Int, object:Int, field:Int);
	FieldSet(object:Int, field:Int, source:Int);
	ArrayGet(destination:Int, array:Int, index:Int);
	ArraySet(array:Int, index:Int, source:Int);
	GetI8(destination:Int, pointer:Int, offset:Int);
	GetI16(destination:Int, pointer:Int, offset:Int);
	GetMem(destination:Int, pointer:Int, offset:Int);
	SetI8(pointer:Int, offset:Int, source:Int);
	SetI16(pointer:Int, offset:Int, source:Int);
	SetMem(pointer:Int, offset:Int, source:Int);
	ArraySize(destination:Int, array:Int);

	/** The address of an array's first element, for raw GetMem/SetMem access once its index is known to be in range. */
	RefData(destination:Int, array:Int);

	MakeEnum(destination:Int, constructor:Int, arguments:Array<Int>);
	EnumIndex(destination:Int, value:Int);
	EnumField(destination:Int, value:Int, constructor:Int, field:Int);
	JumpSignedLessOrEqual(left:Int, right:Int, target:Int);
	JumpSignedLess(left:Int, right:Int, target:Int);

	/** Jumps when `left` is below `right` as unsigned integers, so a negative `left` never jumps: one test for 0 <= left < right. */
	JumpUnsignedLess(left:Int, right:Int, target:Int);

	JumpNull(value:Int, target:Int);
	JumpEqual(left:Int, right:Int, target:Int);
	JumpTrue(condition:Int, target:Int);

	/**
	 * The complements of the jumps above, so a branch whose taken side is written next jumps to the other side. For integers the
	 * complement of `<` is `>=` and of `<=` is `>` (`JumpSignedGreaterOrEqual`, `JumpSignedGreater`). For floats it is "not less"
	 * (`JumpNotLess`) and "not greater or equal" (`JumpNotGreaterOrEqual`), which also jump when either side is NaN; the VM
	 * compares those as floats, never as signed integers.
	 */
	JumpFalse(condition:Int, target:Int);

	JumpSignedGreaterOrEqual(left:Int, right:Int, target:Int);

	/** The complement of `JumpUnsignedLess`: jumps unless `left` is below `right` as unsigned integers. */
	JumpUnsignedGreaterOrEqual(left:Int, right:Int, target:Int);
	JumpSignedGreater(left:Int, right:Int, target:Int);

	JumpNotNull(value:Int, target:Int);
	JumpNotEqual(left:Int, right:Int, target:Int);
	JumpNotLess(left:Int, right:Int, target:Int);
	JumpNotGreaterOrEqual(left:Int, right:Int, target:Int);
	Jump(target:Int);

	/**
	 * A jump table on an Int register: to `targets[value]` when `0 <= value < targets.length`, else to the next instruction. HashLink
	 * takes only forward offsets, so every target comes after the switch.
	 */
	Switch(value:Int, targets:Array<Int>);

	/**
	 * A position jumps, traps and switches name by `id`, unique in its function. Lowering gives block `b` the label `b` and
	 * numbers its other labels after the last block. The writer leaves a label out of the opcodes (`HlWriter.layout`).
	 */
	Label(id:Int);
	Return(register:Int);
	Throw(register:Int);
	Rethrow(register:Int);
}
