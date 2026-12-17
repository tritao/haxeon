package cli.live;

typedef LiveDescription = {
	final revision:Int;
	/** The revision the build's patch applies to; -1 from a compiler that does not say. */
	final baseRevision:Int;
	final moduleIdentity:String;
	final requiresReload:Bool;
	/** Why the compiler could not publish a patch, as "code entity" lines. */
	final reloadReasons:Array<String>;
	final patchAvailable:Bool;
	final changedFunctions:Array<String>;
}

/** Publication compatibility is checked before the live host invokes the runtime patcher. */
@:nullSafety(Strict)
class LivePublication {
	public static function canPatch(current:LiveDescription, candidate:LiveDescription):Bool
		return candidate.moduleIdentity == current.moduleIdentity
			&& candidate.patchAvailable
			&& candidate.baseRevision == current.revision
			&& !candidate.requiresReload;
}
