package compiler.compilation;

/**
 * The artifact of one build (`CompileResult.artifact`). Each backend's is its own class (`HlArtifact`, `WasmArtifact`,
 * `HlcArtifact`), so that holding a result links no backend; `BackendArtifacts` reads one where a caller knows which built it.
 */
interface BackendArtifact {
	/** What was emitted, as the error of reading it as another backend's artifact names it. */
	function description():String;

	/** The bytes of the emitted module that a cached result retains; 0 for sources. */
	function retainedBytes():Int;

	/** The bytes of the patch delivered with the module; 0 when there is none. */
	function patchByteLength():Int;

	/** This artifact as a repeat of its build delivers it: the module is the one already delivered, so nothing is patched. */
	function delivered():BackendArtifact;
}
