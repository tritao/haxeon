package build;

import haxe.io.Path;
import platform.Target;
import platform.ToolchainInfo;
import sys.FileSystem;

enum abstract BuildProfile(String) from String to String {
	var Debug = "debug";
	var Release = "release";
}

/** Immutable facts captured once at the boundary of a build. */
class BuildEnvironment {
	public final projectRoot:String;
	public final buildRoot:String;
	public final target:Target;
	public final profile:BuildProfile;
	public final toolchain:ToolchainInfo;

	/** Set for the instrumented build flavor: what its native code is compiled to probe. */
	public final instrument:Null<project.PackageManifest.InstrumentManifest>;

	public function new(projectRoot:String, buildRoot:String, profile:BuildProfile = BuildProfile.Debug, ?target:Target,
			?toolchain:ToolchainInfo,
			?instrument:project.PackageManifest.InstrumentManifest) {
		var canonicalRoot = FileSystem.fullPath(projectRoot);
		this.projectRoot = Path.normalize(canonicalRoot);
		this.buildRoot = Path.normalize(Path.isAbsolute(buildRoot) ? buildRoot : Path.join([canonicalRoot, buildRoot]));
		this.target = target == null ? Target.detectHost() : target;
		this.profile = profile;
		this.toolchain = toolchain == null ? ToolchainInfo.detect(this.target) : toolchain;
		this.instrument = instrument;
	}

	public static function fromCurrentDirectory(buildDirectory:String = "out",
			profile:BuildProfile = BuildProfile.Debug):BuildEnvironment {
		var root = FileSystem.fullPath(Sys.getCwd());
		var directory = buildDirectory == null ? "out" : buildDirectory;
		return new BuildEnvironment(root, Path.join([root, directory]), profile);
	}
}
