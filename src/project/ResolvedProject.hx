package project;

import haxe.io.Path;

@:nullSafety(Strict)
class ResolvedProject {
	public final root:String;
	public final manifestPath:String;
	public final manifest:PackageManifest;
	public final rootPackage:ResolvedPackage;
	public final packages:ResolvedPackageGraph;
	public final lockfile:PackageLockfile;

	/**
	 * Where the project's builds keep their state and outputs: the manifest's `outputDir` under the project, unless the
	 * build names another (`haxeon build --build-dir`).
	 */
	public final buildDirectory:String;

	public function new(root:String, manifestPath:String, manifest:PackageManifest, rootPackage:ResolvedPackage,
			packages:ResolvedPackageGraph,
			?lockfile:PackageLockfile, ?buildDirectory:String) {
		this.root = root;
		this.manifestPath = manifestPath;
		this.manifest = manifest;
		this.rootPackage = rootPackage;
		this.packages = packages;
		this.lockfile = lockfile == null ? new PackageLockfile([]) : lockfile;
		this.buildDirectory = Path.normalize(buildDirectory == null
			? Path.join([root, manifest.outputDir]) : buildDirectory);
	}

	/** The same project, building in `directory` (absolute) instead. */
	public function withBuildDirectory(directory:String):ResolvedProject
		return new ResolvedProject(root, manifestPath, manifest, rootPackage, packages, lockfile, directory);
}
