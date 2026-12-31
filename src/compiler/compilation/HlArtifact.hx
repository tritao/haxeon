package compiler.compilation;

import compiler.backend.hl.HlCode;
import compiler.core.InternalError;
import std.bytes.Bytes;

/** What a HashLink build emits: the module and what binds it to a running one. */
class HlArtifact implements BackendArtifact {
	/** HLB: the bytecode module. */
	public final module:HlCode;

	/** Function indices in the emitted module, which may differ from incremental slots. */
	public final functionIndices:Map<String, Int>;

	/** HLI 4: the module identity, the revision and the initializer's name. */
	public final runtimeIdentity:Bytes;

	/** HLP 14: the patch from the build's base revision to this one, or null when the build is not delivered as a patch. */
	public final patchBytes:Null<Bytes>;

	/** The module as HLB 9 module sections (`HlSectionWriter`), whose function indices are the ones the loader's link gives. */
	public final sections:std.bytes.SegmentedBytes;

	/** The id of `sections`' bytes (`HlSectionOutput.buildId`), which the driver writes beside the module as `.build-id`. */
	public final buildId:String;

	public function new(module:HlCode, functionIndices:Map<String, Int>, runtimeIdentity:Bytes, patchBytes:Null<Bytes>,
			sections:std.bytes.SegmentedBytes, buildId:String) {
		this.module = module;
		this.functionIndices = functionIndices;
		this.runtimeIdentity = runtimeIdentity;
		this.patchBytes = patchBytes;
		this.sections = sections;
		this.buildId = buildId;
	}

	/** `artifact` as a HashLink one; a build by another backend is an error. */
	public static function of(artifact:BackendArtifact):HlArtifact {
		var build:Null<HlArtifact> = artifact is HlArtifact ? cast artifact : null;
		if (build == null)
			throw new InternalError('The build emitted ${artifact.description()}, not a HashLink module');
		return build;
	}

	public function description():String
		return "a HashLink module";

	public function retainedBytes():Int
		return sections.length;

	public function patchByteLength():Int {
		var patch = patchBytes;
		return patch == null ? 0 : patch.length;
	}

	public function delivered():BackendArtifact
		return new HlArtifact(module, functionIndices, runtimeIdentity, null, sections, buildId);
}
