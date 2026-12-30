package compiler.types.typing;

/**
 * Names the language service leaves out of completion: none, as `String` has no members that only `--compat=haxe` has.
 * Delete this once `LanguageServiceCompletion` no longer asks.
 */
class HaxeStringApi {
	@:processWide("never written")
	public static final MEMBERS:Array<String> = [];
}
