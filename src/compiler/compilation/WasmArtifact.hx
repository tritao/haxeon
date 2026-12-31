package compiler.compilation;

import compiler.core.InternalError;
import std.bytes.Bytes;

/** What a Wasm build emits. */
class WasmArtifact implements BackendArtifact {
	public final bytes:Bytes;

	public function new(bytes:Bytes)
		this.bytes = bytes;

	/** `artifact` as a Wasm one; a build by another backend is an error. */
	public static function of(artifact:BackendArtifact):WasmArtifact {
		var build:Null<WasmArtifact> = artifact is WasmArtifact ? cast artifact : null;
		if (build == null)
			throw new InternalError('The build emitted ${artifact.description()}, not a Wasm module');
		return build;
	}

	public function description():String
		return "a Wasm module";

	public function retainedBytes():Int
		return bytes.length;

	public function patchByteLength():Int
		return 0;

	public function delivered():BackendArtifact
		return this;
}
