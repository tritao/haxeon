package compiler.modules;

import compiler.core.Source.SourceFile;

/**
 * The module holding the shared helpers of the types no declaration owns (the hash of `Int`, the equality of an array or of an
 * anonymous structure): their one owner, whichever entry, root or analysis asks for them (docs/design/HELPER_OWNERSHIP.md). Each
 * of a session's entries would otherwise hold a copy, which a build of another entry joins to its own.
 *
 * To a build it is a module like any other: every session state has it (`SessionState`), every build reaches it
 * (`FrontendGraphPhase`), and its units are typed, lowered, pruned, kept, rolled back and stored like any module's units. Nothing
 * else is in it. Its source is empty, no import can name it, and its path is under a directory no file can be in, so neither a
 * source root nor a manifest replaces or removes it. Editors list nothing of it (`ModuleState.isSourceFile`).
 */
@:nullSafety(Strict)
class SharedHelperModule {
	public static inline final NAME = "$shared-helpers";

	public static inline final PATH = "<generated>/shared-helpers";

	/** A new, empty helper module, for a new session state. */
	public static function make():ModuleState
		return new ModuleState(NAME, new SourceFile(PATH, ""));
}
