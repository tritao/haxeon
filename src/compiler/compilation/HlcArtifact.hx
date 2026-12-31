package compiler.compilation;

import compiler.core.InternalError;

/** What a C build emits: the sources (docs/design/AOT_BACKEND.md), which the driver writes and may compile. */
class HlcArtifact implements BackendArtifact {
	public final files:Array<compiler.backend.c.HlcFile>;

	public function new(files:Array<compiler.backend.c.HlcFile>)
		this.files = files;

	/** `artifact` as a C one; a build by another backend is an error. */
	public static function of(artifact:BackendArtifact):HlcArtifact {
		var build:Null<HlcArtifact> = artifact is HlcArtifact ? cast artifact : null;
		if (build == null)
			throw new InternalError('The build emitted ${artifact.description()}, not C');
		return build;
	}

	public function description():String
		return "C";

	public function retainedBytes():Int
		return 0;

	public function patchByteLength():Int
		return 0;

	public function delivered():BackendArtifact
		return this;
}
