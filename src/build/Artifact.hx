package build;

enum ArtifactKind {
	Diagnostics;
	HashLinkModule;

	/** The program as C on the HashLink runtime (`--target=hlc`), which a native build compiles and links (docs/design/PROJECT_BUILDS.md). */
	CModule;

	HashLinkPatch;
	WasmModule;
	CompilationUnit;
	NativeObject;
	NativeStaticLibrary;
	NativeSharedLibrary;
	FfiNativeSharedLibrary;
	FfiInterface;
	GeneratedSource;
	Executable;
	NativeRuntime;
}

/** A logical output and its artifact-level requirements. */
class Artifact {
	public final id:ArtifactId;
	public final dependencies:Array<ArtifactId>;
	public final details:Map<String, String>;

	public function new(id:ArtifactId, ?dependencies:Array<ArtifactId>, ?details:Map<String, String>) {
		this.id = id;
		this.dependencies = dependencies == null ? [] : dependencies.copy();
		this.dependencies.sort((a, b) -> std.Comparison.compare(a.key(), b.key()));
		this.details = new Map();
		if (details != null)
			for (key => value in details)
				this.details.set(key, value);
	}

	public static function kindName(kind:ArtifactKind):String
		return switch kind {
			case Diagnostics: "Diagnostics";
			case HashLinkModule: "HashLinkModule";
			case CModule: "CModule";
			case HashLinkPatch: "HashLinkPatch";
			case WasmModule: "WasmModule";
			case CompilationUnit: "CompilationUnit";
			case NativeObject: "NativeObject";
			case NativeStaticLibrary: "NativeStaticLibrary";
			case NativeSharedLibrary: "NativeSharedLibrary";
			case FfiNativeSharedLibrary: "FfiNativeSharedLibrary";
			case FfiInterface: "FfiInterface";
			case GeneratedSource: "GeneratedSource";
			case Executable: "Executable";
			case NativeRuntime: "NativeRuntime";
		};
}
