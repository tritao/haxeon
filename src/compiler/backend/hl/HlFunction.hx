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

	public inline function toInt():Int
		return this;

	public static inline function fromInt(id:Int):HlDebugLocation
		return new HlDebugLocation(id);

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

	/** The body's stored layout (`HlBody.writeTo`), zigzag-transposed and LZ4-compressed when `packedSize` is not 0. */
	var packed:Null<Bytes> = null;

	var packedSize = 0;
	var packedPrefix = 0;

	@:processWide("shared empty list for functions with no debug locations")
	static final EMPTY_LOCATIONS:haxe.ds.ReadOnlyArray<HlDebugLocation> = [];

	@:processWide("shared empty list for functions with no debug assignments")
	static final EMPTY_ASSIGNMENTS:haxe.ds.ReadOnlyArray<HlDebugAssignment> = [];

	@:processWide("shared empty list for functions referencing no other function slots")
	static final EMPTY_SLOTS:haxe.ds.ReadOnlyArray<Int> = [];

	/** Decoded symbolic instructions (for tests and diagnostics; compiler passes read `body` directly). */
	public var opcodes(get, never):Array<HlInstruction>;

	public var debugLocations(get, never):haxe.ds.ReadOnlyArray<HlDebugLocation>;
	var knownDebugLocations:Null<haxe.ds.ReadOnlyArray<HlDebugLocation>>;
	var packedDebugLocations:Null<Bytes> = null;
	var packedDebugLocationCount = 0;

	/** Flat `[name, position, scopeEnd, ...]` triples for debug assignments, avoiding per-assignment heap objects. */
	public final packedDebugAssignments:haxe.ds.ReadOnlyArray<Int>;

	public var debugAssignments(get, never):haxe.ds.ReadOnlyArray<HlDebugAssignment>;

	public function new(type:Int, functionIndex:Int, registers:Array<Int>, opcodes:Null<Array<HlInstruction>>,
			?debugLocations:haxe.ds.ReadOnlyArray<HlDebugLocation>,
			?debugAssignments:haxe.ds.ReadOnlyArray<HlDebugAssignment>, ?body:HlBody,
			?packedDebugAssignments:haxe.ds.ReadOnlyArray<Int>) {
		this.type = type;
		this.functionIndex = functionIndex;
		this.registers = registers;
		this.columns = body != null ? body : opcodes == null ? HlBody.EMPTY : HlBody.encode(opcodes);
		this.knownDebugLocations = if (debugLocations == null
			|| debugLocations.length == 0) EMPTY_LOCATIONS else debugLocations;
		if (packedDebugAssignments != null && packedDebugAssignments.length > 0) {
			this.packedDebugAssignments = packedDebugAssignments;
		} else if (debugAssignments != null && debugAssignments.length > 0) {
			var packed:Array<Int> = [];
			packed.resize(debugAssignments.length * 3);
			var at = 0;
			for (assignment in debugAssignments) {
				packed[at] = assignment.name;
				packed[at + 1] = assignment.position;
				packed[at + 2] = assignment.scopeEnd;
				at += 3;
			}
			this.packedDebugAssignments = packed;
		} else {
			this.packedDebugAssignments = EMPTY_SLOTS;
		}
	}

	/** Constructs a function directly from a flat `HlBody` without allocating `HlInstruction` objects. */
	public static inline function ofBody(type:Int, functionIndex:Int, registers:Array<Int>, body:HlBody,
			?debugLocations:haxe.ds.ReadOnlyArray<HlDebugLocation>,
			?debugAssignments:haxe.ds.ReadOnlyArray<HlDebugAssignment>,
			?packedDebugAssignments:haxe.ds.ReadOnlyArray<Int>):HlFunction
		return new HlFunction(type, functionIndex, registers, null, debugLocations, debugAssignments, body,
			packedDebugAssignments);

	/** Updates `type` in place during Phase 2 of parallel lowering before the function is published. */
	@:allow(compiler.backend.hl.lower)
	inline function setType(next:Int):Void
		type = next;

	/** Remaps string indices in `packedDebugAssignments` in place during Phase 2 merge before the function is published. */
	@:allow(compiler.backend.hl.lower)
	function remapDebugAssignmentNames(baseStrings:Int, remapStrings:Array<Int>):Void {
		var packed = packedDebugAssignments;
		if (packed.length == 0)
			return;
		var mutable:Array<Int> = cast packed;
		var at = 0;
		while (at < mutable.length) {
			var name = mutable[at];
			if (name >= baseStrings)
				mutable[at] = remapStrings[name - baseStrings];
			at += 3;
		}
	}

	function get_debugAssignments():haxe.ds.ReadOnlyArray<HlDebugAssignment> {
		var packed = packedDebugAssignments;
		if (packed.length == 0)
			return EMPTY_ASSIGNMENTS;
		var result:Array<HlDebugAssignment> = [];
		var at = 0;
		while (at < packed.length) {
			result.push({name: packed[at], position: packed[at + 1], scopeEnd: packed[at + 2]});
			at += 3;
		}
		return result;
	}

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
		var prefix = packedPrefix;
		var decoded = portable.Lz4.decompressTranspose4(stored, 0, stored.length, prefix, (size - prefix) >> 2, true);
		return HlBody.readFrom(decoded, 0, size, false);
	}

	function get_debugLocations():haxe.ds.ReadOnlyArray<HlDebugLocation> {
		var held = knownDebugLocations;
		if (held != null)
			return held;
		var stored = packedDebugLocations;
		if (stored == null)
			return EMPTY_LOCATIONS;
		var result:Array<HlDebugLocation> = [];
		result.resize(packedDebugLocationCount);
		var pos = 0, out = 0, limit = stored.length;
		while (pos < limit) {
			var loc = HlDebugLocation.fromInt(stored.getInt32(pos));
			var runLen = stored.getInt32(pos + 4);
			pos += 8;
			for (_ in 0...runLen)
				result[out++] = loc;
		}
		return result;
	}

	/** Whether this function has any debug locations, without decoding packed locations. */
	public inline function hasDebugLocations():Bool
		return debugLocationCount() > 0;

	/** Number of debug locations, without decoding packed locations. */
	public inline function debugLocationCount():Int {
		var held = knownDebugLocations;
		return held != null ? held.length : packedDebugLocationCount;
	}

	/**
	 * Feeds the function's debug locations into `d` with canonicalized anchor numbers (matching `HlSectionWriter.sameCode`),
	 * walking RLE runs directly when packed so no array is allocated.
	 */
	public function digestDebugLocations(d:portable.WideDigest, anchorMap:Map<Int, Int>, spans:Bool):Void {
		var count = debugLocationCount();
		d.int(count);
		if (count == 0)
			return;
		var nextAnchor = 0;
		inline function feedOne(location:HlDebugLocation):Void {
			var anchor = location.anchor, mapped = anchorMap.get(anchor);
			if (mapped == null) {
				mapped = nextAnchor++;
				anchorMap.set(anchor, mapped);
			}
			d.int(mapped);
			d.int(location.line);
			if (spans) {
				d.int(location.column);
				d.int(location.endLine);
				d.int(location.endColumn);
				d.int(location.start);
				d.int(location.end);
				d.int(location.flags);
				d.bool(location.generatedText);
			}
		}
		var held = knownDebugLocations;
		if (held != null) {
			for (location in held)
				feedOne(location);
		} else {
			var stored = packedDebugLocations;
			if (stored != null) {
				var pos = 0, limit = stored.length;
				while (pos < limit) {
					var loc = HlDebugLocation.fromInt(stored.getInt32(pos));
					var runLen = stored.getInt32(pos + 4);
					pos += 8;
					for (_ in 0...runLen)
						feedOne(loc);
				}
			}
		}
		if (nextAnchor > 0)
			anchorMap.clear();
	}

	/** Whether this function still holds an unpacked body or unpacked debug locations to release in `pack`. */
	public inline function bodyDecoded():Bool
		return (columns != null && columns.length > 0)
			|| (knownDebugLocations != null && knownDebugLocations.length >= 4 && packedDebugLocations == null);

	/**
	 * Holds the body packed until a build reads it again: a session keeps every function it lowered between builds, and only
	 * the few in a changed section are read again. The packed form is made once; a function whose columns a build took back
	 * (`unpack`) only lets them go. When `keepReferencedSlots` is true (live patching), the distinct referenced function slots
	 * are cached before releasing `columns` so `HlModuleAssembler.referencesAny` never decodes the body.
	 */
	public function pack(scratch:portable.Lz4Scratch, keepReferencedSlots:Bool = false):Void {
		packDebugLocations();
		var held = columns;
		if (held == null || held.length == 0)
			return;
		if (keepReferencedSlots && referencedSlotList == null)
			referencedSlots();
		if (packed == null) {
			var size = held.storedSize();
			var raw = scratch.raw(size);
			held.writeTo(raw, 0);
			var prefix = 4 + ((held.length + 3) & ~3), wordCount = (size - prefix) >> 2;
			var transposed = scratch.extra(size);
			transposed.blit(0, raw, 0, prefix);
			if (wordCount > 0)
				portable.Lz4.transpose4(raw, prefix, transposed, prefix, wordCount, true);
			var room = portable.Lz4.maxCompressedSize(size),
				target = scratch.compressed(room),
				made = portable.Lz4.compressInto(transposed, size, target, portable.Lz4.COMPACT);
			if (made > 0 && made < size) {
				packed = target.sub(0, made);
				packedSize = size;
				packedPrefix = prefix;
			} else {
				packed = raw.sub(0, size);
				packedSize = 0;
				packedPrefix = 0;
			}
		}
		columns = null;
	}

	function packDebugLocations():Void {
		if (packedDebugLocations != null) {
			knownDebugLocations = null;
			return;
		}
		var locs = knownDebugLocations;
		if (locs == null || locs.length < 4)
			return;
		anchors();
		var count = locs.length, runs = 1, prev = locs[0].toInt();
		for (i in 1...count) {
			var cur = locs[i].toInt();
			if (cur != prev) {
				runs++;
				prev = cur;
			}
		}
		if (runs * 2 >= count)
			return;
		var out = Bytes.alloc(runs * 8), pos = 0, runLoc = locs[0].toInt(), runLen = 1;
		for (i in 1...count) {
			var cur = locs[i].toInt();
			if (cur == runLoc)
				runLen++;
			else {
				out.setInt32(pos, runLoc);
				out.setInt32(pos + 4, runLen);
				pos += 8;
				runLoc = cur;
				runLen = 1;
			}
		}
		out.setInt32(pos, runLoc);
		out.setInt32(pos + 4, runLen);
		packedDebugLocations = out;
		packedDebugLocationCount = count;
		knownDebugLocations = null;
	}

	var referencedSlotList:Null<haxe.ds.ReadOnlyArray<Int>> = null;

	/**
	 * Distinct function slots this function's bytecode calls, closes over, or reads/writes via struct accessors
	 * (`HlModuleAssembler.referencesAny`). Computed once and cached before `pack(..., true)` releases the body.
	 */
	public function referencedSlots():haxe.ds.ReadOnlyArray<Int> {
		var known = referencedSlotList;
		if (known != null)
			return known;
		var b = body, len = b.length;
		if (len == 0) {
			referencedSlotList = EMPTY_SLOTS;
			return EMPTY_SLOTS;
		}
		var result:Null<Array<Int>> = null, seen:Null<haxe.ds.IntMap<Bool>> = null;
		inline function addSlot(slot:Int):Void {
			if (result == null) {
				result = [slot];
			} else if (result.length < 16) {
				if (result.indexOf(slot) < 0)
					result.push(slot);
			} else {
				if (seen == null) {
					seen = new haxe.ds.IntMap();
					for (existing in result)
						seen.set(existing, true);
				}
				if (!seen.exists(slot)) {
					seen.set(slot, true);
					result.push(slot);
				}
			}
		}
		for (index in 0...len)
			switch b.opcode(index) {
				case HlOp.Call0 | HlOp.Call1 | HlOp.Call2 | HlOp.CallN | HlOp.StaticClosure | HlOp.InstanceClosure:
					addSlot(b.argB(index));
				case HlOp.StructGet | HlOp.StructSet:
					addSlot(b.poolAt(index, 0));
				default:
			}
		var frozen:haxe.ds.ReadOnlyArray<Int> = result == null ? EMPTY_SLOTS : result;
		referencedSlotList = frozen;
		return frozen;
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
		var locs = debugLocations;
		if (locs.length == 0) {
			distinctAnchors = EMPTY_SLOTS;
			return EMPTY_SLOTS;
		}
		var result:Array<Int> = [], previous = -1;
		for (location in locs)
			if (location.anchor != previous) {
				previous = location.anchor;
				if (result.indexOf(previous) < 0)
					result.push(previous);
			}
		var anchored:haxe.ds.ReadOnlyArray<Int> = if (result.length == 0) EMPTY_SLOTS else result;
		distinctAnchors = anchored;
		return anchored;
	}

	/** `this`, which holds `source`'s debug locations, with the anchors `source` already worked out from them. */
	public function sharingAnchors(source:HlFunction):HlFunction {
		if (knownDebugLocations == source.knownDebugLocations || source.packedDebugLocations != null)
			distinctAnchors = source.distinctAnchors;
		return this;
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
