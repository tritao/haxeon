package build.native;

import platform.HostSystem;
import build.Artifact;
import build.Artifact.ArtifactKind;
import build.BuildEnvironment.BuildProfile;
import build.LoweringContext;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import build.execution.ExecutionAction.ActionFlags;
import build.execution.ExecutionAction.ActionKind;
import compiler.core.InternalError;
import compiler.core.Paths;
import platform.Target;
import platform.Target.TargetAbi;
import platform.Target.TargetArch;
import platform.Target.TargetOs;
import project.ResolvedPackage;

/** Builds a Rust `cdylib` crate via Cargo and publishes its shared library into the package's native directory. */
class NativeCargoProvider {
	public static function lowerPackage(resolvedPackage:ResolvedPackage, artifacts:Array<Artifact>,
			context:LoweringContext):{
				actions:Array<ExecutionAction>,
				artifactActions:Map<String, Array<ActionId>>
			} {
		var native = resolvedPackage.manifest.native,
			cargo = native == null ? null : native.cargo;
		if (cargo == null)
			throw new InternalError('Package "${resolvedPackage.name}" has no native.cargo provider');
		var layout = context.layout,
			target = context.environment.target,
			manifestPath = resolvedPackage.nativeCargoManifest != null ? resolvedPackage.nativeCargoManifest
				: Paths.normalize(Paths.join([resolvedPackage.root, cargo.manifest])),
			targetDir = Paths.join([layout.packageRoot(resolvedPackage.name), "cargo-target"]),
			release = context.environment.profile != BuildProfile.Debug,
			profileDir = release ? "release" : "debug",
			cross = !target.equals(Target.detectHost()),
			triple = cross ? rustTargetTriple(target) : null,
			libraryFile = (target.os == TargetOs.Windows ? "" : "lib") + cargo.library
				+ context.environment.toolchain.sharedLibrarySuffix,
			builtLibrary = triple == null ? Paths.join([targetDir, profileDir, libraryFile]) : Paths.join([
				targetDir,
				triple,
				profileDir,
				libraryFile
			]),
			publishedLibrary = target.isAndroid() ? Paths.join([
				context.environment.buildRoot,
				layout.targetDirectory(),
				"jniLibs",
				layout.androidAbi(),
				libraryFile
			]) : layout.cmakeSharedLibraryPath(resolvedPackage.name, cargo.library),
			buildArgs = ["build", "--manifest-path", manifestPath, "--target-dir", targetDir];
		if (release)
			buildArgs.push("--release");
		if (triple != null) {
			buildArgs.push("--target");
			buildArgs.push(triple);
		}
		if (cargo.cratePackage != null) {
			buildArgs.push("--package");
			buildArgs.push(cargo.cratePackage);
		}
		if (cargo.features.length > 0) {
			buildArgs.push("--features");
			buildArgs.push(cargo.features.join(","));
		}
		var buildId = new ActionId('native-cargo-build:${resolvedPackage.name}:${target.toString()}'),
			publishId = new ActionId('native-cargo-publish:${resolvedPackage.name}:${target.toString()}'),
			inputs = [manifestPath].concat(resolvedPackage.nativeCargoInputs),
			copyAction = HostSystem.isWindows() ? Process("cmd", [
				"/c",
				"copy",
				"/Y",
				builtLibrary,
				publishedLibrary
			], resolvedPackage.root, new Map()) : Process("cp", [
				"-f",
				builtLibrary,
				publishedLibrary
			], resolvedPackage.root, new Map()),
			actions:Array<ExecutionAction> = [
				ExecutionAction.create(buildId, [], inputs, [builtLibrary],
					'Build Cargo crate ${cargo.library} -> $builtLibrary',
					Process("cargo", buildArgs, resolvedPackage.root, new Map()),
					new ActionFlags().delegated().local()),
				ExecutionAction.create(publishId, [buildId], [builtLibrary], [publishedLibrary],
					'Publish Cargo library ${cargo.library} -> $publishedLibrary', copyAction,
					new ActionFlags().local())
			],
			artifactActions:Map<String, Array<ActionId>> = [];
		for (artifact in artifacts)
			if (artifact.id.packageId == resolvedPackage.name && artifact.id.kind == ArtifactKind.NativeSharedLibrary)
				artifactActions.set(artifact.id.key(), [publishId]);
		return {actions: actions, artifactActions: artifactActions};
	}

	/** Maps a Haxeon target to the corresponding Rust target triple for cross-compilation. */
	public static function rustTargetTriple(target:Target):String {
		return switch [target.os, target.arch, target.abi] {
			case [TargetOs.Linux, TargetArch.X64, _]: "x86_64-unknown-linux-gnu";
			case [TargetOs.Linux, TargetArch.Arm64, _]: "aarch64-unknown-linux-gnu";
			case [TargetOs.Linux, TargetArch.X86, _]: "i686-unknown-linux-gnu";
			case [TargetOs.MacOS, TargetArch.Arm64, _]: "aarch64-apple-darwin";
			case [TargetOs.MacOS, TargetArch.X64, _]: "x86_64-apple-darwin";
			case [TargetOs.Windows, TargetArch.X64, TargetAbi.Gnu]: "x86_64-pc-windows-gnu";
			case [TargetOs.Windows, TargetArch.X64, _]: "x86_64-pc-windows-msvc";
			case [TargetOs.Windows, TargetArch.Arm64, _]: "aarch64-pc-windows-msvc";
			case [TargetOs.Windows, TargetArch.X86, TargetAbi.Gnu]: "i686-pc-windows-gnu";
			case [TargetOs.Windows, TargetArch.X86, _]: "i686-pc-windows-msvc";
			case [TargetOs.Android, TargetArch.Arm64, _]: "aarch64-linux-android";
			case [TargetOs.Android, TargetArch.X64, _]: "x86_64-linux-android";
			case [TargetOs.Android, TargetArch.X86, _]: "i686-linux-android";
			case _: throw new InternalError('No Rust target triple mapping for target "${target.toString()}"');
		};
	}
}
