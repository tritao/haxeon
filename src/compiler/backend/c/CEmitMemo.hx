package compiler.backend.c;

import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.query.StoredBackendUnits;

/** The digest of one function's encoded body, with the function and body it was made of. */
typedef CBodyDigest = {
	final fn:IrFunction;
	final body:IrBody;
	final first:Int;
	final second:Int;
	final third:Int;
	final fourth:Int;
}

/**
 * What a session's last C build made that the next one takes again rather than making it: the digests of the function bodies,
 * which `CUnitCache.fingerprint` would otherwise encode the whole program for, and the files, whose copies and digests
 * (`HlcFile.digest`) an unchanged file keeps.
 *
 * One build's is held, of one session, the one whose `StoredBackendUnits` it built with; a build of another session starts
 * over. A held one is never changed, only replaced, and every build makes its own from the functions and files it has, so it
 * holds nothing of those that are gone.
 *
 * From a session's second build on, it also holds that build's tables and what each pass made of them (`CEmitState`), so the next
 * one redoes only what an edit reaches. A first or one-shot build records none of it.
 */
class CEmitMemo {
	@:processWide("caches one immutable C emit memo keyed by StoredBackendUnits owner")
	static var held:Null<CEmitMemo>;

	final owner:StoredBackendUnits;

	/** By function name. */
	public final bodies:Map<String, CBodyDigest>;

	/** By file name. */
	public final files:Map<String, HlcFile>;

	/** Whether `owner` has built before, so this build records what the ones after it take again. */
	public final warm:Bool;

	/** What the last build recorded, or null for a session's first build, which records nothing. */
	public final state:Null<CEmitState>;

	public function new(owner:StoredBackendUnits, bodies:Map<String, CBodyDigest>, files:Map<String, HlcFile>,
			warm:Bool, ?state:CEmitState) {
		this.owner = owner;
		this.bodies = bodies;
		this.files = files;
		this.warm = warm;
		this.state = state;
	}

	/** What the last build with `owner` left, or an empty one. */
	public static function of(owner:StoredBackendUnits):CEmitMemo {
		var last = held;
		return last != null && last.owner == owner
			? new CEmitMemo(owner, last.bodies, last.files, true, last.state) : new CEmitMemo(owner, [], [], false);
	}

	/** Keeps this for its owner's next build. */
	public function keep():Void
		held = this;
}
