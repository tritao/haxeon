package build.native;

import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.Target;
import platform.Target.TargetOs;
import project.Sdk;

/** Options for generating a Ninja build of an AOT C executable (`--target=hlc`). */
typedef AotNinjaOptions = {
	final sdk:String;
	final target:Target;
	final cSourcesDir:String;
	final buildDir:String;
	final outputExecutable:String;
	final exports:Bool;
	/** Built to be debugged: nothing optimized or inlined (`-O0`, `HLC_EXACT_FRAMES`), with full debug information. */
	final development:Bool;
	/** An optimized build with full debug information (`optimized-debug`, ADR 0026): implied by `development`. */
	final ?fullDebugInfo:Bool;
	final ?compilerOverride:String;
	/** The program that links, instead of the compiler or the C++ driver that goes with it. */
	final ?linkerOverride:String;
	final ?ccache:String;
	final ?extraSources:Array<String>;
	final ?extraStaticLibs:Array<String>;
	final ?extraSysLibs:Array<String>;
	final ?extraDefines:Array<String>;
	/** Flags of every compile, after the builder's own, so they win. */
	final ?extraCompileFlags:Array<String>;
	/** Link flags, before the builder's own, and libraries, after the objects, each as a shell takes it. */
	final ?extraLinkFlags:Array<String>;
	final ?extraLinkArguments:Array<String>;
	/** Files that `extraLinkArguments` name, whose change links again. */
	final ?extraLinkInputs:Array<String>;
	final ?usesCxx:Bool;
}

/**
 * Emits a stateless `build.ninja` for an ahead-of-time C executable (`--target=hlc`), matching
 * `cmake/sdk/HaxeonApp.cmake` (`haxeon_add_c_executable`) without invoking CMake.
 */
class AotNinjaBuilder {
	/**
	 * Generates (and writes only if changed) `<buildDir>/build.ninja` from the C files currently in `options.cSourcesDir`,
	 * returning the path to `build.ninja` and the resolved executable output path.
	 */
	public static function writeBuildFile(options:AotNinjaOptions):{ninjaFile:String, output:String} {
		var content = generate(options),
			ninjaFile = Paths.join([options.buildDir, "build.ninja"]);
		HostFiles.createDirectory(options.buildDir);
		HostFiles.createDirectory(Paths.directory(options.outputExecutable));
		NinjaWriter.writeIfChanged(ninjaFile, content);
		return {ninjaFile: ninjaFile, output: options.outputExecutable};
	}

	/** Generates the deterministic `build.ninja` text for `options`. */
	public static function generate(options:AotNinjaOptions):String {
		var sdk = Paths.normalize(options.sdk),
			target = options.target,
			cSourcesDir = Paths.normalize(options.cSourcesDir),
			buildDir = Paths.normalize(options.buildDir),
			output = Paths.normalize(options.outputExecutable);
		if (!HostFiles.exists(cSourcesDir) || !HostFiles.isDirectory(cSourcesDir))
			throw new InternalError('AOT C sources directory is missing: $cSourcesDir');
		var cSources:Array<String> = [];
		for (entry in HostFiles.readDirectory(cSourcesDir))
			if (entry.endsWith(".c"))
				cSources.push(Paths.join([cSourcesDir, entry]));
		std.Comparison.sort(cSources);
		if (cSources.length == 0)
			throw new InternalError('No C sources found in $cSourcesDir');

		var exports = options.exports || nativesRequireExports(cSourcesDir),
			zigActive = options.compilerOverride == null && ZigToolchain.isRequestedByEnv(),
			cc = NativeCompilerSpec.resolveCompiler(options.compilerOverride, target, sdk, zigActive),
			usesCxx = options.usesCxx == true,
			extraSources = [for (extra in options.extraSources ?? []) Paths.normalize(extra)],
			cxxSources = extraSources.any(source -> source.endsWith(".cpp")),
			cxx = (usesCxx || cxxSources) && !NativeCompilerSpec.isMsvcCompiler(cc)
				? options.linkerOverride ?? NativeCompilerSpec.resolveCxxLinker(cc, target, sdk, zigActive) : cc,
			linker = usesCxx ? cxx : cc,
			isMsvc = NativeCompilerSpec.targetsMsvc(target, zigActive) && NativeCompilerSpec.isMsvcCompiler(cc),
			isClangCl = isMsvc && cc.toLowerCase().contains("clang-cl"),
			isClang = isMsvc ? isClangCl : zigActive || NativeCompilerSpec.isClangCompiler(cc),
			objSuffix = isMsvc ? ".obj" : ".o",
			fullDebugInfo = options.development || options.fullDebugInfo == true;

		var libDir = Paths.join([sdk, "lib", target.toString()]);
		if (!HostFiles.exists(libDir))
			throw new UsageError('Haxeon SDK ($sdk) has no libraries for ${target.toString()} in $libDir');
		var libPrefix = isMsvc ? "" : "lib",
			libSuffix = isMsvc ? ".lib" : ".a",
			hlDebug = Paths.join([libDir, '${libPrefix}hl-debug$libSuffix']),
			hlAot = Paths.join([libDir, '${libPrefix}hl-aot$libSuffix']),
			hlStack = Paths.join([libDir, '${libPrefix}haxeon-stack$libSuffix']),
			hlAotMain = Paths.join([libDir, '${libPrefix}haxeon-aot-main$libSuffix']),
			hlFfi = Paths.join([libDir, '${libPrefix}ffi$libSuffix']),
			hasFfi = HostFiles.exists(hlFfi),
			usePrebuiltMain = !fullDebugInfo && !zigActive && options.compilerOverride == null
				&& (options.extraDefines == null || options.extraDefines.length == 0)
				&& (options.extraCompileFlags == null || options.extraCompileFlags.length == 0)
				&& HostFiles.exists(hlAotMain),
			sdkInclude = Sdk.includeDirectory(sdk),
			sdkSrc = Paths.join([sdk, "src"]);

		var ninja = new NinjaWriter();
		ninja.header("Generated by Haxeon AotNinjaBuilder", isMsvc);
		ninja.variable("cc", NinjaWriter.shellArg(cc, isMsvc));
		if (!isMsvc)
			ninja.variable("linker", NinjaWriter.shellArg(linker, false));
		if (cxxSources)
			ninja.variable("cxx", NinjaWriter.shellArg(cxx, isMsvc));
		ninja.blank();

		// A build debugged keeps its symbol table and DWARF as the compiler wrote them.
		var objcopy = target.os == TargetOs.Linux && !fullDebugInfo
			? NativeCompilerSpec.resolveObjcopy(sdk, zigActive) : null;
		// Apple's linker leaves the DWARF in the object files: `dsymutil` gathers it into `OUTPUT.dSYM`, which the stack
		// traces read (native/aot/hlc_stack.c), in every build mode.
		var dsymutil = target.os == TargetOs.MacOS && !zigActive ? NativeCompilerSpec.resolveDsymutil() : null;
		NativeCompilerSpec.compileRule(ninja, "cc", "cc", "cflags", "CC", isMsvc,
			NativeCompilerSpec.ccachePrefix(options.ccache, isMsvc));
		if (cxxSources)
			NativeCompilerSpec.compileRule(ninja, "cxx", "cxx", "cxxflags", "CXX", isMsvc,
				NativeCompilerSpec.ccachePrefix(options.ccache, isMsvc));
		if (isMsvc)
			NativeCompilerSpec.msvcLinkRule(ninja, "link_exe", NativeCompilerSpec.resolveMsvcLinker(cc, target.arch),
				"/OUT:$out");
		else {
			var linkCmd = "$linker -o $out @$out.rsp $ldflags $libs";
			if (objcopy != null)
				linkCmd +=
					' && ${NinjaWriter.shellArg(objcopy, false)} --strip-all --keep-section=!.debug_aranges --keep-section=.debug_* $$out';
			if (dsymutil != null)
				linkCmd += ' && ${NinjaWriter.shellArg(dsymutil, false)} $$out -o $$out.dSYM';
			ninja.rule("link_exe", linkCmd, "LINK $out", null, null, "$out.rsp", "$in");
		}

		var cFlags = buildCompileFlags(cSourcesDir, sdkInclude, target, options.development, fullDebugInfo, isMsvc,
			isClang,
			options.extraDefines)
			.concat([for (flag in options.extraCompileFlags ?? []) NinjaWriter.shellArg(flag, isMsvc)]),
			cFlagsStr = cFlags.join(" "),
			// The same flags but for the C standard.
			cxxFlagsStr = cFlags.filter(flag -> !flag.startsWith("-std=") && flag != "/std:c11"
				&& flag != "/experimental:c11atomics").join(" "),
			allSources = usePrebuiltMain ? cSources.copy() : cSources.concat([
				Paths.join([sdkSrc, "haxeon_app.c"]),
				Paths.join([sdkSrc, "hlc_main.c"])
			]);
		if (options.development) {
			allSources.push(Paths.join([sdkSrc, "hlc_stack.c"]));
			allSources.push(Paths.join([sdkSrc, "hlc_stack_symbols.c"]));
			allSources.push(Paths.join([sdkSrc, "hlc_stack_dwarf.c"]));
			allSources.push(Paths.join([sdkSrc, "hlc_stack_unwind.c"]));
		}
		var sdkEnd = allSources.length;
		for (extra in extraSources)
			allSources.push(extra);

		var objects:Array<String> = [];
		for (index in 0...allSources.length) {
			var src = allSources[index],
				stem = Paths.withoutDirectory(src),
				prefix = index < cSources.length ? "gen" : (index < sdkEnd ? "sdk" : "static"),
				obj = Paths.join([buildDir, "obj", prefix, stem + objSuffix]);
			objects.push(obj);
			if (src.endsWith(".cpp"))
				ninja.build([obj], "cxx", [src], null, [{name: "cxxflags", value: cxxFlagsStr}]);
			else
				ninja.build([obj], "cc", [src], null, [{name: "cflags", value: cFlagsStr}]);
		}

		var extraStaticLibs = [for (lib in options.extraStaticLibs ?? []) Paths.normalize(lib)],
			implicitDeps:Array<String> = extraStaticLibs.concat([hlDebug, hlAot]);
		if (usePrebuiltMain)
			implicitDeps.push(hlAotMain);
		if (!options.development)
			implicitDeps.push(hlStack);
		if (hasFfi)
			implicitDeps.push(hlFfi);
		for (input in options.extraLinkInputs ?? []) {
			var path = Paths.normalize(input);
			if (implicitDeps.indexOf(path) < 0)
				implicitDeps.push(path);
		}

		var linkFlags = [for (flag in options.extraLinkFlags ?? []) NinjaWriter.escapeDollar(flag)]
			.concat(buildLinkFlags(target, exports, fullDebugInfo, isMsvc));
		if (target.os == TargetOs.Linux && !isMsvc && !zigActive) {
			var fast = options.development
				? NativeCompilerSpec.fastLinkerFlag(linker)
				: NativeCompilerSpec.releaseLinkerFlag(linker);
			if (fast != null)
				linkFlags.push(fast);
		}
		var libs = buildLinkLibs(target, exports, options.development, isMsvc, hlDebug, hlAot, hlStack,
			usePrebuiltMain ? hlAotMain : null, hasFfi ? hlFfi : null, extraStaticLibs,
			options.extraLinkArguments ?? [], options.extraSysLibs ?? []);

		ninja.blank();
		ninja.build([output], "link_exe", objects, implicitDeps, [
			{name: "ldflags", value: linkFlags.join(" ")},
			{name: "libs", value: libs.join(" ")}
		], true);
		ninja.defaultTargets([output]);
		return ninja.toString();
	}

	static function buildCompileFlags(cSourcesDir:String, sdkInclude:String, target:Target, development:Bool,
			fullDebugInfo:Bool, isMsvc:Bool, isClang:Bool, extraDefines:Null<Array<String>>):Array<String> {
		var flags = isMsvc ? ["/MD", "/std:c11", "/experimental:c11atomics", development ? "/Od" : "/O2"] : [
			"-std=gnu11",
			development ? "-O0" : "-O2"
		];
		for (flag in NativeCompilerSpec.aotModuleFlags(isMsvc, isClang, target.arch, fullDebugInfo))
			flags.push(flag);
		if (!development && !isMsvc && target.os == TargetOs.Linux && target.arch == Target.TargetArch.X64)
			flags.push("-fno-plt");
		var defines:Array<String> = [];
		if (development)
			defines.push("HLC_EXACT_FRAMES");
		if (isMsvc || target.os == TargetOs.Windows)
			defines.push("HL_IMPORT=extern");
		if (extraDefines != null)
			for (def in extraDefines)
				defines.push(def);
		for (def in defines)
			flags.push(NativeCompilerSpec.define(def, isMsvc));
		flags.push(NativeCompilerSpec.includeDirectory(cSourcesDir, isMsvc));
		flags.push(NativeCompilerSpec.includeDirectory(sdkInclude, isMsvc));
		return flags;
	}

	static function buildLinkFlags(target:Target, exports:Bool, fullDebugInfo:Bool, isMsvc:Bool):Array<String> {
		var flags:Array<String> = [];
		if (isMsvc) {
			flags.push("/STACK:8388608");
			flags.push("/DEBUG");
			flags.push("/INCREMENTAL:NO");
			flags.push("/OPT:REF");
			flags.push("/OPT:NOICF");
		} else {
			if (target.os == TargetOs.Windows) {
				flags.push("-Wl,--stack,8388608");
				flags.push("-municode");
			} else if (target.os == TargetOs.MacOS) {
				flags.push("-Wl,-rpath,@executable_path");
				if (exports)
					flags.push("-Wl,-export_dynamic");
				else
					flags.push("-Wl,-dead_strip");
			} else {
				flags.push(NativeCompilerSpec.ORIGIN_RPATH);
				flags.push("-Wl,--as-needed");
				if (exports)
					flags.push("-Wl,--export-dynamic");
				else
					flags.push("-Wl,--gc-sections");
				if (!fullDebugInfo)
					flags.push("-Wl,--compress-debug-sections=zlib");
			}
		}
		return flags;
	}

	static function buildLinkLibs(target:Target, exports:Bool, development:Bool, isMsvc:Bool, hlDebug:String,
			hlAot:String, hlStack:String, hlAotMain:Null<String>, hlFfi:Null<String>, extraStaticLibs:Array<String>,
			extraLinkArguments:Array<String>, extraSysLibs:Array<String>):Array<String> {
		var libs:Array<String> = [];
		for (archive in extraStaticLibs)
			libs.push(NinjaWriter.shellArg(archive, isMsvc));
		for (argument in extraLinkArguments)
			libs.push(NinjaWriter.escapeDollar(argument));
		if (hlAotMain != null)
			// MSVC link.exe does not search static libraries for entry points (wmain/wWinMain), failing with LNK1561
			// unless haxeon-aot-main.lib is linked whole-archive.
			libs.push(isMsvc ? NinjaWriter.shellArg("/WHOLEARCHIVE:" + hlAotMain, true)
				: NinjaWriter.shellArg(hlAotMain, false));
		if (!development)
			libs.push(NinjaWriter.shellArg(hlStack, isMsvc));
		libs.push(NinjaWriter.shellArg(hlDebug, isMsvc));
		if (exports) {
			if (isMsvc)
				libs.push(NinjaWriter.shellArg("/WHOLEARCHIVE:" + hlAot, true));
			else if (target.os == TargetOs.MacOS)
				libs.push("-Wl,-force_load," + NinjaWriter.shellArg(hlAot, false));
			else {
				libs.push("-Wl,--whole-archive");
				libs.push(NinjaWriter.shellArg(hlAot, false));
				libs.push("-Wl,--no-whole-archive");
			}
		} else {
			libs.push(NinjaWriter.shellArg(hlAot, isMsvc));
		}
		if (hlFfi != null)
			libs.push(NinjaWriter.shellArg(hlFfi, isMsvc));
		for (formatted in NinjaWriter.formatSysLibs(extraSysLibs, isMsvc))
			libs.push(formatted);
		for (formatted in NinjaWriter.formatSysLibs(NativeCompilerSpec.vmSystemLibraries(target.os), isMsvc))
			libs.push(formatted);
		return libs;
	}

	static function nativesRequireExports(cSourcesDir:String):Bool {
		var natives = Paths.join([cSourcesDir, "natives.txt"]);
		if (!HostFiles.exists(natives))
			return false;
		for (line in HostFiles.readText(natives).split("\n")) {
			var trimmed = line.trim();
			if (trimmed == "open" || trimmed.startsWith("hashlink "))
				return true;
		}
		return false;
	}
}
