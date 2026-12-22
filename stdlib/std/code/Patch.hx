package std.code;

#if wasm
#error "std.code loads and patches HashLink modules: it is not available on Wasm"
#end
import std.bytes.Bytes;
import std.code.CodeNatives;

/** What the header of a patch says: the revision it applies to, the one it makes, and how many functions it carries. */
typedef PatchSummary = {
	final baseRevision:Int;
	final revision:Int;
	final functionCount:Int;
}

/**
 * A patch (HLP) that moves a loaded module from `baseRevision` to `revision`, with the functions it replaces, by name. Apply
 * it with `LoadedModule.apply`.
 */
class Patch {
	/** The revision the module must run for the patch to apply. */
	public final baseRevision:Int;

	/** The revision the module runs once the patch applied. */
	public final revision:Int;

	/** The patch as the compiler wrote it. */
	public final bytes:Bytes;

	/** The functions the patch replaces, by name. */
	public final changedFunctions:Array<String>;

	/** A patch from `baseRevision` to the later `revision`; throws for revisions that do not advance or an empty patch. */
	public function new(baseRevision:Int, revision:Int, bytes:Bytes, changedFunctions:Array<String>) {
		if (baseRevision < 0 || revision <= baseRevision)
			throw Exception("patch revisions must advance from a non-negative base");
		if (bytes.length == 0 || changedFunctions.length == 0)
			throw Exception("a patch needs its bytes and the functions it changes");
		this.baseRevision = baseRevision;
		this.revision = revision;
		this.bytes = bytes;
		this.changedFunctions = changedFunctions.copy();
	}

	/** The header of the patch in `bytes`, as the runtime reads it, or `BadFormat` when it is not a patch. */
	public static function inspect(bytes:Bytes):Result<PatchSummary, CodeError> {
		var summary = CodeNatives.inspectPatch(bytes.getData(), bytes.length);
		if (summary < 0)
			return Err(BadFormat("the runtime rejected the patch bytes"));
		return Ok({baseRevision: summary >>> 22, revision: (summary >>> 12) & 0x3FF, functionCount: summary & 0xFFF});
	}

	/**
	 * Whether the patch carries guards: functions it drops that stored closures may still reach (HLP 12, written by
	 * `HlSectionPatch`). Every patch still runs `LoadedModule.applyRebuilding` around the update so retained caches and
	 * custom paint keys are refreshed even when no function is dropped. Steps over the sections, removed paths and
	 * renames to the guard count; an artifact it cannot read counts as guarded, the safe answer.
	 */
	public function hasGuards():Bool {
		var length:Int = bytes.length;
		// Magic "HLP", version, 16-byte module ID.
		if (length < 20 || bytes.get(0) != "H".code || bytes.get(1) != "L".code || bytes.get(2) != "P".code
			|| bytes.get(3) != SECTIONS_VERSION)
			return true;
		var cursor:Array<Int> = [20];
		readIndex(cursor); // base revision
		readIndex(cursor); // revision
		for (_ in 0...readIndex(cursor)) {
			skipText(cursor);
			if (cursor[0] < 0 || cursor[0] + 4 > length)
				return true;
			var size = bytes.getInt32(cursor[0]);
			if (size < 0)
				return true;
			cursor[0] += 4 + size;
		}
		for (_ in 0...readIndex(cursor)) {
			skipText(cursor);
			if (cursor[0] < 0 || cursor[0] + 4 > length)
				return true;
			cursor[0] += 4;
		}
		for (_ in 0...readIndex(cursor))
			skipText(cursor);
		for (_ in 0...readIndex(cursor) * 3)
			skipText(cursor);
		var guards = readIndex(cursor);
		return guards != 0 || cursor[0] < 0 || cursor[0] > length;
	}

	static inline final SECTIONS_VERSION:Int = 13;

	/** Steps over a length-prefixed text at `cursor[0]`; -1 past the end. */
	function skipText(cursor:Array<Int>):Void {
		var size = readIndex(cursor);
		if (size < 0 || cursor[0] < 0)
			cursor[0] = -1;
		else
			cursor[0] += size;
	}

	/** HLP's variable-length index (`HlBytecodeInput.index`), read at `cursor[0]`, which it advances; -1 past the end. */
	function readIndex(cursor:Array<Int>):Int {
		var at:Int = cursor[0];
		if (at < 0 || at >= bytes.length) {
			cursor[0] = -1;
			return -1;
		}
		var first:Int = bytes.get(at);
		if ((first & 0x80) == 0) {
			cursor[0] = at + 1;
			return first & 0x7F;
		}
		if ((first & 0x40) == 0) {
			if (at + 1 >= bytes.length) {
				cursor[0] = -1;
				return -1;
			}
			cursor[0] = at + 2;
			var v:Int = bytes.get(at + 1) | ((first & 31) << 8);
			return (first & 0x20) == 0 ? v : -v;
		}
		if (at + 3 >= bytes.length) {
			cursor[0] = -1;
			return -1;
		}
		cursor[0] = at + 4;
		var v:Int = ((first & 31) << 24) | (bytes.get(at + 1) << 16) | (bytes.get(at + 2) << 8) | bytes.get(at + 3);
		return (first & 0x20) == 0 ? v : -v;
	}
}
