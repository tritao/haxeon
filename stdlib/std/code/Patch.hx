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
	 * Whether the patch carries guards: functions it drops that stored closures may still reach, as the runtime's
	 * HLP reader (`hl_patch_read`) reports. An artifact the runtime cannot read counts as guarded, the safe answer.
	 */
	public function hasGuards():Bool
		return CodeNatives.patchHasGuards(bytes.getData(), bytes.length) != 0;
}
