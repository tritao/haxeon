package project;

import compiler.core.Paths;
import platform.TargetLayout;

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

	/**
	 * Where the sources that `[[generate]]` items declare are made. The projects of a workspace share one directory, under its
	 * build root, so that a library's generated module is one file however many projects use it. A project outside any
	 * workspace, or built in a directory of its own (`withBuildDirectory`), has one in its build directory.
	 */
	public final generatorDirectory:String;

	public function new(root:String, manifestPath:String, manifest:PackageManifest, rootPackage:ResolvedPackage,
			packages:ResolvedPackageGraph,
			?lockfile:PackageLockfile, ?buildDirectory:String, ?generatorDirectory:String) {
		this.root = root;
		this.manifestPath = manifestPath;
		this.manifest = manifest;
		this.rootPackage = rootPackage;
		this.packages = packages;
		this.lockfile = lockfile == null ? new PackageLockfile([]) : lockfile;
		this.buildDirectory = Paths.normalize(buildDirectory == null
			? Paths.join([root, manifest.outputDir]) : buildDirectory);
		this.generatorDirectory = generatorDirectory == null
			? TargetLayout.generatorsBelow(this.buildDirectory) : Paths.normalize(generatorDirectory);
	}

	/**
	 * The same project, building in `directory` (absolute) instead, so nothing is written to its workspace's. Projects that a
	 * command builds side by side in directories of `buildRoot` share their generated sources there.
	 */
	public function withBuildDirectory(directory:String, ?buildRoot:String):ResolvedProject
		return new ResolvedProject(root, manifestPath, manifest, rootPackage, packages, lockfile, directory,
			TargetLayout.generatorsBelow(buildRoot ?? directory));
}
