package project;

import project.FfiManifest.ResolvedFfiAudit;
import project.FfiManifest.ResolvedFfiImport;
import project.PackageManifest.GenerateManifest;
import project.sources.PackageSource;

typedef ResolvedGenerator = {
	final config:GenerateManifest;
	final inputPath:String;
}

/** Paths in a resolved package have already been canonicalized, but for `logicalRoot` and the `ffiAudits`. */
class ResolvedPackage {
	public final id:PackageId;
	public final name:String;
	public final root:String;

	/** `root` as the project reaches it, from its own directory through its path dependencies: a `LogicalPath`. */
	public final logicalRoot:String;

	public final manifest:PackageManifest;
	/** The file the manifest was read from: the default one in `root`, or the one a path dependency names. */
	public final manifestPath:String;
	public final source:PackageSource;
	public final sourceRoots:Array<String>;
	public final unscopedSourceRoots:Array<String>;
	public final sources:Array<String>;
	public final dependencies:Array<String>;
	public final nativeSources:Array<String>;
	public final includeDirs:Array<String>;
	public final nativeCMakeInputs:Array<String>;
	public final nativeCargoManifest:Null<String>;
	public final nativeCargoInputs:Array<String>;
	public final nativeHxonFile:Null<String>;
	public final nativeHxonInputs:Array<String>;
	public final ffiInterfaces:Array<String>;
	public final ffiProjections:Array<String>;
	public final ffiImports:Array<ResolvedFfiImport>;
	public final ffiAudits:Array<ResolvedFfiAudit>;
	public final generators:Array<ResolvedGenerator>;

	public function new(name:String, root:String, manifest:PackageManifest, manifestPath:String,
			sourceRoots:Array<String>,
			unscopedSourceRoots:Array<String>,
			sources:Array<String>, dependencies:Array<String>, nativeSources:Array<String>, includeDirs:Array<String>,
			nativeCMakeInputs:Array<String>,
			ffiInterfaces:Array<String>, ffiProjections:Array<String>, ?ffiImports:Array<ResolvedFfiImport>,
			?source:PackageSource, ?nativeCargoManifest:String, ?nativeCargoInputs:Array<String>,
			?generators:Array<ResolvedGenerator>, ?ffiAudits:Array<ResolvedFfiAudit>, ?logicalRoot:String,
			?nativeHxonFile:String, ?nativeHxonInputs:Array<String>) {
		this.id = manifest.packageId;
		this.name = name;
		this.root = root;
		this.logicalRoot = logicalRoot == null ? root : logicalRoot;
		this.manifest = manifest;
		this.manifestPath = manifestPath;
		this.source = source == null ? PackageSource.Path(root) : source;
		this.sourceRoots = sourceRoots.copy();
		this.unscopedSourceRoots = unscopedSourceRoots.copy();
		this.sources = sources.copy();
		this.dependencies = dependencies.copy();
		this.nativeSources = nativeSources.copy();
		this.includeDirs = includeDirs.copy();
		this.nativeCMakeInputs = nativeCMakeInputs.copy();
		this.nativeCargoManifest = nativeCargoManifest;
		this.nativeCargoInputs = nativeCargoInputs == null ? [] : nativeCargoInputs.copy();
		this.nativeHxonFile = nativeHxonFile;
		this.nativeHxonInputs = nativeHxonInputs == null ? [] : nativeHxonInputs.copy();
		this.ffiInterfaces = ffiInterfaces.copy();
		this.ffiProjections = ffiProjections.copy();
		this.ffiImports = ffiImports == null ? [] : ffiImports.copy();
		this.ffiAudits = ffiAudits == null ? [] : ffiAudits.copy();
		this.generators = generators == null ? [] : generators.copy();
	}

	/** This package with `native` as its native libraries, a variant of them. */
	public function withNative(native:PackageManifest.NativeManifest, cmakeInputs:Array<String>,
			?hxonFile:String, ?hxonInputs:Array<String>):ResolvedPackage
		return new ResolvedPackage(name, root, manifest.withNative(native), manifestPath, sourceRoots,
			unscopedSourceRoots,
			sources, dependencies, [], [], cmakeInputs, ffiInterfaces, ffiProjections, ffiImports, source, null, [],
			generators, ffiAudits, logicalRoot, hxonFile, hxonInputs);
}
