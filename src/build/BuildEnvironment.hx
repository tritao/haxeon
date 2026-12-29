package build;

import platform.HostFiles;
import std.fs.Files;
import compiler.core.Paths;
import platform.Target;
import platform.TargetLayout;
import platform.ToolchainInfo;
import project.ResolvedProject;

enum abstract BuildProfile(String) from String to String {
	var Debug = "debug";
	var Release = "release";
}

/** Immutable facts captured once at the boundary of a build. */
class BuildEnvironment {
	public final projectRoot:String;
	public final buildRoot:String;

	/** `ResolvedProject.generatorDirectory` for a project's build, else the build root's own. */
	public final generatorDirectory:String;

	public final target:Target;
	public final profile:BuildProfile;
	public final toolchain:ToolchainInfo;

	/** Set for the instrumented build flavor: what its native code is compiled to probe. */
	public final instrument:Null<project.PackageManifest.InstrumentManifest>;

	public function new(projectRoot:String, buildRoot:String, profile:BuildProfile = BuildProfile.Debug, ?target:Target,
			?toolchain:ToolchainInfo,
			?instrument:project.PackageManifest.InstrumentManifest, ?generatorDirectory:String) {
		var canonicalRoot = HostFiles.fullPath(projectRoot);
		this.projectRoot = Paths.normalize(canonicalRoot);
		this.buildRoot = Paths.normalize(Paths.isAbsolute(buildRoot)
			? buildRoot : Paths.join([canonicalRoot, buildRoot]));
		this.generatorDirectory = generatorDirectory == null
			? TargetLayout.generatorsBelow(this.buildRoot) : generatorDirectory;
		this.target = target == null ? Target.detectHost() : target;
		this.profile = profile;
		this.toolchain = toolchain == null ? ToolchainInfo.detect(this.target) : toolchain;
		this.instrument = instrument;
	}

	/**
	 * The environment of a build of `project` alone; an instrumented one has a build root of its own
	 * (`ProjectBuild.outputDirectory`). Whatever reads a project's build outputs starts here too, so that it looks where the
	 * build writes them.
	 */
	public static function ofProject(project:ResolvedProject, profile:BuildProfile, target:Target,
			instrument:Bool = false):BuildEnvironment
		return new BuildEnvironment(project.root, ProjectBuild.outputDirectory(project, instrument), profile, target,
			null,
			instrument ? project.manifest.instrument : null, project.generatorDirectory);

	public static function fromCurrentDirectory(buildDirectory:String = "out",
			profile:BuildProfile = BuildProfile.Debug):BuildEnvironment {
		var root = HostFiles.fullPath(Files.workingDirectory().toString());
		var directory = buildDirectory == null ? "out" : buildDirectory;
		return new BuildEnvironment(root, Paths.join([root, directory]), profile);
	}
}
