package compiler.backend.hl;

import compiler.core.InternalError;
import compiler.ir.IrPosition;
import std.bytes.Bytes;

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

	/** Whether the location names a place in source: a call an inline frame was made at may name none. */
	public var located(get, never):Bool;

	inline function get_located():Bool
		return position().located();

	/** Whether the inline frames of `first` and `second`, of one build, are the same functions called at the same places. */
	public static function sameFrames(first:HlDebugLocation, second:HlDebugLocation):Bool {
		while (first.isInlined()) {
			if (!second.isInlined() || first.inlinedFunction() != second.inlinedFunction())
				return false;
			first = first.inlinedAt();
			second = second.inlinedAt();
			if (first == second)
				return true;
			if (first.located != second.located)
				return false;
			if (first.located
				&& (first.anchor != second.anchor || first.line != second.line || first.column != second.column
				|| first.endLine != second.endLine || first.endColumn != second.endColumn || first.start != second.start
				|| first.end != second.end || first.generatedText != second.generatedText))
				return false;
		}
		return !second.isInlined();
	}

	/** Whether the opcode was inlined from another function, which `inlinedFunction` and `inlinedAt` then name. */
	public inline function isInlined():Bool
		return position().isInlined();

	/** The `IrSymbol` id of the innermost function the opcode was inlined from (`IrPosition.inlinedFunction`). */
	public inline function inlinedFunction():Int
		return position().inlinedFunction();

	/** Where that innermost function was called, which may itself be inlined. */
	public inline function inlinedAt():HlDebugLocation
		return new HlDebugLocation(position().inlinedAt().toInt());

	/** This location inside the inline frames of `row`. */
	public function inFramesOf(row:IrPosition):HlDebugLocation
		return new HlDebugLocation(position().inlinedFrom(row.inlinedFunction(), row.inlinedAt()).toInt());

	public function withoutInlining():HlDebugLocation
		return new HlDebugLocation(position().withoutInlining().toInt());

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

	/** The type of each register. Read from the packed form each time while the function is packed, so a loop takes it once. */
	public var registers(get, never):Array<Int>;

	var heldRegisters:Null<Array<Int>>;

	/** How many `registers` there are, without reading them. */
	public final registerCount:Int;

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
	static final EMPTY_LOCATIONS:std.collections.ReadonlyArray<HlDebugLocation> = [];

	@:processWide("shared empty list for functions with no debug assignments")
	static final EMPTY_ASSIGNMENTS:std.collections.ReadonlyArray<HlDebugAssignment> = [];

	@:processWide("shared empty list for functions referencing no other function slots")
	static final EMPTY_SLOTS:std.collections.ReadonlyArray<Int> = [];

	/** Decoded symbolic instructions (for tests and diagnostics; compiler passes read `body` directly). */
	public var opcodes(get, never):Array<HlInstruction>;

	public var debugLocations(get, never):std.collections.ReadonlyArray<HlDebugLocation>;
	var knownDebugLocations:Null<std.collections.ReadonlyArray<HlDebugLocation>>;
	final debugLocationTotal:Int;

	/** Flat `[name, position, scopeEnd, ...]` triples for debug assignments, avoiding per-assignment heap objects. */
	public var packedDebugAssignments(get, never):std.collections.ReadonlyArray<Int>;

	var heldAssignments:Null<std.collections.ReadonlyArray<Int>>;

	/**
	 * The registers, the debug assignments and the debug locations as `packTables` laid them out, LZ4-compressed when
	 * `tablesSize` is not 0. Null until they are first packed.
	 */
	var tables:Null<Bytes> = null;

	var tablesSize = 0;

	public var debugAssignments(get, never):std.collections.ReadonlyArray<HlDebugAssignment>;

	public function new(type:Int, functionIndex:Int, registers:Array<Int>, opcodes:Null<Array<HlInstruction>>,
			?debugLocations:std.collections.ReadonlyArray<HlDebugLocation>,
			?debugAssignments:std.collections.ReadonlyArray<HlDebugAssignment>, ?body:HlBody,
			?packedDebugAssignments:std.collections.ReadonlyArray<Int>) {
		this.type = type;
		this.functionIndex = functionIndex;
		this.heldRegisters = registers;
		this.registerCount = registers.length;
		this.columns = body != null ? body : opcodes == null ? HlBody.EMPTY : HlBody.encode(opcodes);
		this.knownDebugLocations = if (debugLocations == null
			|| debugLocations.length == 0) EMPTY_LOCATIONS else debugLocations;
		this.debugLocationTotal = debugLocations == null ? 0 : debugLocations.length;
		if (packedDebugAssignments != null && packedDebugAssignments.length > 0) {
			this.heldAssignments = packedDebugAssignments;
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
			this.heldAssignments = packed;
		} else {
			this.heldAssignments = EMPTY_SLOTS;
		}
	}

	/**
	 * The variables of the functions inlined into this one, which its inline frames show: of each, the marker whose inline chain
	 * names the frame (an `HlDebugLocation`), the `IrSymbol` id of its name, its register, and the opcode that sets it (-1 when
	 * it is set on entry). Ids of this process, so no table of a module has to be renumbered with it.
	 */
	public var inlineVariables(default, null):std.collections.ReadonlyArray<Int> = EMPTY_SLOTS;

	/** The integers per entry of `inlineVariables`. */
	public static inline final INLINE_VARIABLE_STRIDE = 4;

	/** The name of the debug assignments that only make the VM keep an inlined function's variable. **/
	public static inline final INLINE_ASSIGNMENT = "$inline";

	/** Constructs a function directly from a flat `HlBody` without allocating `HlInstruction` objects. */
	public static inline function ofBody(type:Int, functionIndex:Int, registers:Array<Int>, body:HlBody,
			?debugLocations:std.collections.ReadonlyArray<HlDebugLocation>,
			?debugAssignments:std.collections.ReadonlyArray<HlDebugAssignment>,
			?packedDebugAssignments:std.collections.ReadonlyArray<Int>,
			?inlineVariables:std.collections.ReadonlyArray<Int>):HlFunction {
		var result = new HlFunction(type, functionIndex, registers, null, debugLocations, debugAssignments, body,
			packedDebugAssignments);
		if (inlineVariables != null && inlineVariables.length > 0)
			result.inlineVariables = inlineVariables;
		return result;
	}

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

	function get_debugAssignments():std.collections.ReadonlyArray<HlDebugAssignment> {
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
		var decoded = compiler.core.HostCompression.decompressTranspose4(stored, 0, stored.length, prefix,
			(size - prefix) >> 2, true);
		return HlBody.readFrom(decoded, 0, size, false);
	}

	function get_debugLocations():std.collections.ReadonlyArray<HlDebugLocation> {
		var held = knownDebugLocations;
		if (held != null)
			return held;
		return locationsIn(unpackedTables());
	}

	function locationsIn(words:Bytes):std.collections.ReadonlyArray<HlDebugLocation> {
		var count = debugLocationTotal, result:Array<HlDebugLocation> = [];
		if (count == 0)
			return EMPTY_LOCATIONS;
		result.resize(count);
		var at = tableWords() - count << 2, last = 0;
		for (index in 0...count) {
			last += words.getInt32(at);
			result[index] = HlDebugLocation.fromInt(last);
			at += 4;
		}
		return result;
	}

	function get_registers():Array<Int> {
		var held = heldRegisters;
		return held != null ? held : registersIn(unpackedTables());
	}

	function registersIn(words:Bytes):Array<Int> {
		var result:Array<Int> = [];
		result.resize(registerCount);
		for (index in 0...registerCount)
			result[index] = words.getInt32(index << 2);
		return result;
	}

	function get_packedDebugAssignments():std.collections.ReadonlyArray<Int> {
		var held = heldAssignments;
		return held != null ? held : assignmentsIn(unpackedTables());
	}

	function assignmentsIn(words:Bytes):std.collections.ReadonlyArray<Int> {
		var at = registerCount << 2,
			count = tableWords() - registerCount - debugLocationTotal;
		if (count == 0)
			return EMPTY_SLOTS;
		var result:Array<Int> = [];
		result.resize(count);
		for (index in 0...count) {
			result[index] = words.getInt32(at) + (index < 3 ? 0 : result[index - 3]);
			at += 4;
		}
		return result;
	}

	@:processWide("each thread's own buffer to expand packed tables in, read before the thread expands others")
	static final tablesBuffer = new std.thread.ThreadLocal<Bytes>();

	/** Releases the calling thread's packed-table decompression buffer. */
	public static function releaseThreadScratch():Void
		tablesBuffer.value = null;

	/** The words `packTables` laid out, from the first byte of what this gives on: this thread's buffer, until it is asked again. */
	function unpackedTables():Bytes {
		var stored = tables;
		if (stored == null)
			throw new InternalError("A packed HashLink function has no tables");
		if (tablesSize == 0)
			return stored;
		#if hl
		var buffer = tablesBuffer.value;
		if (buffer == null || buffer.length < tablesSize) {
			buffer = Bytes.alloc(tablesSize + (tablesSize >> 1));
			tablesBuffer.value = buffer;
		}
		compiler.core.HostCompression.decompressTranspose4To(stored, 0, stored.length, buffer.getData(), 0,
			tablesSize >> 2,
			true);
		return buffer;
		#else
		return compiler.core.HostCompression.decompressTranspose4(stored, 0, stored.length, 0, tablesSize >> 2, true);
		#end
	}

	/** How many words `tables` holds. */
	inline function tableWords():Int {
		var stored = tables;
		return tablesSize != 0 ? tablesSize >> 2 : stored == null ? 0 : stored.length >> 2;
	}

	/** Whether this function has any debug locations, without decoding packed locations. */
	public inline function hasDebugLocations():Bool
		return debugLocationCount() > 0;

	/** Number of debug locations, without decoding packed locations. */
	public inline function debugLocationCount():Int
		return debugLocationTotal;

	/**
	 * Feeds the function's debug locations into `d` with canonicalized anchor numbers (matching `HlSectionWriter.sameCode`).
	 */
	public function digestDebugLocations(d:compiler.core.WideDigest, anchorMap:Map<Int, Int>, spans:Bool):Void {
		var count = debugLocationCount();
		d.int(count);
		if (count == 0)
			return;
		var nextAnchor = 0;
		for (location in debugLocations) {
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
				nextAnchor = digestFrames(d, location, anchorMap, nextAnchor);
			}
		}
		if (spans) {
			d.int(inlineVariables.length);
			var at = 0;
			while (at < inlineVariables.length) {
				nextAnchor = digestFrames(d, HlDebugLocation.fromInt(inlineVariables[at]), anchorMap, nextAnchor);
				d.string(compiler.ir.IrSymbol.at(inlineVariables[at + 1]).name);
				d.int(inlineVariables[at + 2]);
				d.int(inlineVariables[at + 3]);
				at += INLINE_VARIABLE_STRIDE;
			}
		}
		if (nextAnchor > 0)
			anchorMap.clear();
	}

	/** The inline frames of `location` in `d`, with anchors numbered as `digestDebugLocations` numbers them; the next number. */
	static function digestFrames(d:compiler.core.WideDigest, location:HlDebugLocation, anchorMap:Map<Int, Int>,
			nextAnchor:Int):Int {
		d.bool(location.isInlined());
		while (location.isInlined()) {
			d.string(compiler.ir.IrSymbol.at(location.inlinedFunction()).name);
			location = location.inlinedAt();
			d.bool(location.located);
			if (location.located) {
				var anchor = location.anchor, mapped = anchorMap.get(anchor);
				if (mapped == null) {
					mapped = nextAnchor++;
					anchorMap.set(anchor, mapped);
				}
				d.int(mapped);
				d.int(location.line);
				d.int(location.column);
				d.int(location.endLine);
				d.int(location.endColumn);
				d.int(location.start);
				d.int(location.end);
				d.bool(location.generatedText);
			}
			d.bool(location.isInlined());
		}
		return nextAnchor;
	}

	/** Whether this function still holds an unpacked body or unpacked tables to release in `pack`. */
	public inline function bodyDecoded():Bool
		return (columns != null && columns.length > 0) || (heldRegisters != null && wordsToPack() >= TABLES_WORTH);

	/**
	 * Holds the body packed until a build reads it again: a session keeps every function it lowered between builds, and only
	 * the few in a changed section are read again. The packed form is made once; a function whose columns a build took back
	 * (`unpack`) only lets them go. When `keepReferencedSlots` is true (live patching), the distinct referenced function slots
	 * are cached before releasing `columns` so `HlModuleAssembler.referencesAny` never decodes the body.
	 */
	public function pack(scratch:compiler.core.Lz4Scratch, keepReferencedSlots:Bool = false):Void {
		packTables(scratch);
		var held = columns;
		if (held == null || held.length == 0)
			return;
		if (keepReferencedSlots && referencedSlotList == null)
			referencedSlots();
		if (packed == null) {
			var size = held.storedSize();
			var raw = scratch.raw(size);
			held.writeTo(raw, 0);
			if (!compiler.core.HostCompression.available) {
				packed = raw.sub(0, size);
				packedSize = 0;
				packedPrefix = 0;
			} else {
				var prefix = 4 + ((held.length + 3) & ~3), wordCount = (size - prefix) >> 2;
				var transposed = scratch.extra(size);
				transposed.blit(0, raw, 0, prefix);
				if (wordCount > 0)
					compiler.core.HostCompression.transpose4(raw, prefix, transposed, prefix, wordCount, true);
				var room = compiler.core.HostCompression.maxCompressedSize(size),
					target = scratch.compressed(room),
					made = compiler.core.HostCompression.compressInto(transposed, size, target,
						compiler.core.HostCompression.COMPACT);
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
		}
		columns = null;
	}

	/** Moves what `pack` made out of the heap (`ColdArena`), where every read of it finds it. */
	public function keepCold():Void {
		var stored = packed;
		// A body not compressed is read as a view of what holds it, which one held still may be.
		if (stored != null && packedSize == 0)
			packed = compiler.core.ColdArena.copied(stored);
		else
			compiler.core.ColdArena.keep(stored);
		compiler.core.ColdArena.keep(tables);
	}

	/** The fewest words `packTables` packs: below it the lists take no more than the packed form. */
	static inline final TABLES_WORTH = 4;

	function wordsToPack():Int {
		var assignments = heldAssignments;
		return registerCount + (assignments == null ? 0 : assignments.length) + debugLocationTotal;
	}

	/**
	 * Holds the registers, the debug assignments and the debug locations as one block: each a word, the assignments as steps from
	 * the one before and the locations as steps from the last, which mostly are small.
	 */
	function packTables(scratch:compiler.core.Lz4Scratch):Void {
		var registers = heldRegisters, assignments = heldAssignments, locations = knownDebugLocations;
		if (registers == null || assignments == null || locations == null)
			return;
		var words = wordsToPack();
		if (words < TABLES_WORTH)
			return;
		// Made once, as the body's packed form: a build that took the lists back (`unpack`) only lets them go.
		if (tables != null) {
			heldRegisters = null;
			heldAssignments = null;
			knownDebugLocations = null;
			return;
		}
		anchors();
		var size = words << 2, raw = scratch.raw(size), at = 0;
		for (register in registers) {
			raw.setInt32(at, register);
			at += 4;
		}
		for (index in 0...assignments.length) {
			raw.setInt32(at, assignments[index] - (index < 3 ? 0 : assignments[index - 3]));
			at += 4;
		}
		var last = 0;
		for (location in locations) {
			var next = location.toInt();
			raw.setInt32(at, next - last);
			last = next;
			at += 4;
		}
		if (!compiler.core.HostCompression.available) {
			tables = raw.sub(0, size);
			tablesSize = 0;
		} else {
			var transposed = scratch.extra(size);
			compiler.core.HostCompression.transpose4(raw, 0, transposed, 0, words, true);
			var target = scratch.compressed(compiler.core.HostCompression.maxCompressedSize(size)),
				made = compiler.core.HostCompression.compressInto(transposed, size, target,
					compiler.core.HostCompression.COMPACT);
			if (made > 0 && made < size) {
				tables = target.sub(0, made);
				tablesSize = size;
			} else {
				tables = raw.sub(0, size);
				tablesSize = 0;
			}
		}
		heldRegisters = null;
		heldAssignments = null;
		knownDebugLocations = null;
	}

	var referencedSlotList:Null<std.collections.ReadonlyArray<Int>> = null;

	/**
	 * Distinct function slots this function's bytecode calls, closes over, or reads/writes via struct accessors
	 * (`HlModuleAssembler.referencesAny`). Computed once and cached before `pack(..., true)` releases the body.
	 */
	public function referencedSlots():std.collections.ReadonlyArray<Int> {
		var known = referencedSlotList;
		if (known != null)
			return known;
		var b = body, len = b.length;
		if (len == 0) {
			referencedSlotList = EMPTY_SLOTS;
			return EMPTY_SLOTS;
		}
		var result:Null<Array<Int>> = null, seen:Null<Map<Int, Bool>> = null;
		inline function addSlot(slot:Int):Void {
			if (result == null) {
				result = [slot];
			} else if (result.length < 16) {
				if (result.indexOf(slot) < 0)
					result.push(slot);
			} else {
				if (seen == null) {
					seen = new Map<Int, Bool>();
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
		var frozen:std.collections.ReadonlyArray<Int> = result == null ? EMPTY_SLOTS : result;
		referencedSlotList = frozen;
		return frozen;
	}

	/**
	 * Holds the columns and the tables again until the next `pack`, for a build that reads them several times. Only the thread that owns
	 * the function for the build may call it.
	 */
	public function unpack():Void {
		if (columns == null)
			columns = body;
		if (heldRegisters == null) {
			var words = unpackedTables();
			heldAssignments = assignmentsIn(words);
			knownDebugLocations = locationsIn(words);
			heldRegisters = registersIn(words);
		}
	}

	/**
	 * Whether a validation that keeps its marks (`HlValidator.validate` with marks) checked this function: a function never changes,
	 * so a later module that holds it is not checked for it again.
	 */
	public var validated = false;

	var distinctAnchors:Null<std.collections.ReadonlyArray<Int>> = null;

	/**
	 * The anchors the debug locations count from, each once, in the order they first appear: what the files a function names
	 * and the places its encoding depends on follow from. Kept with the function, which never changes.
	 */
	public function anchors():std.collections.ReadonlyArray<Int> {
		var known = distinctAnchors;
		if (known != null)
			return known;
		var locs = debugLocations;
		if (locs.length == 0) {
			distinctAnchors = EMPTY_SLOTS;
			return EMPTY_SLOTS;
		}
		var result:Array<Int> = [], previous = -1, previousInlined = -1;
		for (location in locs) {
			if (location.anchor != previous) {
				previous = location.anchor;
				if (result.indexOf(previous) < 0)
					result.push(previous);
			}
			// A call an inline frame was made at counts from an anchor too.
			if (location.isInlined() && location.toInt() != previousInlined) {
				previousInlined = location.toInt();
				addCallAnchors(location, result);
			}
		}
		for (index in 0...Math.trunc(inlineVariables.length / INLINE_VARIABLE_STRIDE))
			addCallAnchors(HlDebugLocation.fromInt(inlineVariables[index * INLINE_VARIABLE_STRIDE]), result);
		var anchored:std.collections.ReadonlyArray<Int> = if (result.length == 0) EMPTY_SLOTS else result.copy();
		distinctAnchors = anchored;
		return anchored;
	}

	static function addCallAnchors(location:HlDebugLocation, into:Array<Int>):Void {
		while (location.isInlined()) {
			location = location.inlinedAt();
			if (location.located && into.indexOf(location.anchor) < 0)
				into.push(location.anchor);
		}
	}

	/** `this`, which holds `source`'s debug locations, with the anchors `source` already worked out from them. */
	public function sharingAnchors(source:HlFunction):HlFunction {
		if (knownDebugLocations == source.knownDebugLocations || source.tables != null)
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
	ArrayGetUnchecked(destination:Int, array:Int, index:Int);
	ArraySetUnchecked(array:Int, index:Int, source:Int);
	Select(destination:Int, condition:Int, whenTrue:Int, whenFalse:Int);
	FloatUnary(destination:Int, source:Int, op:Int);
	SpanGet(destination:Int, span:Int, index:Int, kind:Int);
	BitCast(destination:Int, source:Int);
	AllocArray(destination:Int, type:Int, length:Int);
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
