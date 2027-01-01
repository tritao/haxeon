package compiler;

/** The names of the build modes (`--build-mode`), as the command line and the compiler's requests spell them. */
class BuildModes {
	/** The JIT's build: development metadata, and ahead of time nothing optimized, every Haxe call a frame. */
	public static inline final DEVELOPMENT = "development";

	/** What ships: optimized, with line tables and inline records only. */
	public static inline final RELEASE = "release";

	/**
	 * A release build ahead of time with full debug information, every Haxe local by name, to debug what ships (ADR 0026,
	 * decision 6).
	 */
	public static inline final OPTIMIZED_DEBUG = "optimized-debug";
}
