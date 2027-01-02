import build.BuildEnvironment;
import build.BuildEnvironment.BuildProfile;
import build.native.AotNinjaBuilder;
import build.native.CMakeToolchain;
import build.native.MsvcEnvironment;
import build.native.NativeCompilerSpec;
import build.native.NativeFileOps;
import build.native.NativeHxonCMake;
import build.native.NativeHxonModel;
import build.native.NativeHxonNinja;
import build.native.NativeHxonProvider.NativeHxonTargetExport;
import build.native.NativeStaticSymbols;
import build.native.NinjaWriter;
import build.native.StaticLinkManifest;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.HostSystem;
import platform.Target;
import platform.Target.TargetAbi;
import platform.Target.TargetArch;
import platform.Target.TargetOs;
import platform.ToolchainInfo;
import project.PackageManifest;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.fs.Files;
import std.process.Environment;

/**
 * Unit tests for the `native.hxon` + Ninja native build pipeline:
 * `NativeHxonModel`, `NativeHxonProvider.generateNinja`, `NativeStaticSymbols`,
 * `AotNinjaBuilder.generate`, and `NativeFileOps`.
 */
class NativeHxonPipelineMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function expectEqual<T>(actual:T, expected:T, label:String):Void {
		if (actual != expected)
			throw '$label: expected "$expected", got "$actual"';
	}

	static function requireTarget(model:NativeHxonModel, name:String):build.native.NativeHxonModel.NativeHxonTarget {
		var t = model.target(name);
		if (t == null)
			throw 'Missing expected target "$name"';
		return t;
	}

	static function expectContains(haystack:String, needle:String, label:String):Void {
		if (!haystack.contains(needle))
			throw '$label: expected to find "$needle" in:\n$haystack';
	}

	static function expectNotContains(haystack:String, needle:String, label:String):Void {
		if (haystack.contains(needle))
			throw '$label: did not expect "$needle" in:\n$haystack';
	}

	static function main():Void {
		var tmpRoot = Paths.normalize(Paths.join([
			Files.workingDirectory().toString(),
			"out",
			"test-native-hxon-pipeline"
		]));
		removeTree(tmpRoot);
		HostFiles.createDirectory(tmpRoot);
		try {
			testModelEvaluation(tmpRoot);
			testModelErrors(tmpRoot);
			testNinjaGenerationLinuxAndWindows(tmpRoot);
			testCrossPackageExportsInNinja(tmpRoot);
			testCMakeGeneration(tmpRoot);
			testNativeHxonVariants(tmpRoot);
			testStaticSymbols(tmpRoot);
			testAotNinjaBuilder(tmpRoot);
			testAotPrebuiltMainContracts(tmpRoot);
			testMsvcLinker(tmpRoot);
			testStaticLinkManifest(tmpRoot);
			testCMakeFlagParity(tmpRoot);
			testNativeFileOps(tmpRoot);
		} catch (error:Exception) {
			removeTree(tmpRoot);
			throw error;
		}
		removeTree(tmpRoot);
		println("PASS: NativeHxonModel, NativeHxonProvider, NativeStaticSymbols, AotNinjaBuilder, and NativeFileOps");
	}

	static function testModelEvaluation(tmpRoot:String):Void {
		var hxon =
			'
let base_sources = ["src/core.c", "src/extra.c"]

native {
  name = "demo"

  target "core" #core {
    kind = "static"
    c_std = "c11"
    sources = base_sources - ["src/extra.c"]
    public_includes = ["include"]
    public_defines = ["DEMO_CORE=1"]
    sys_libs = ["m"]
    static_symbols = "^demo_"
  }

  target "demo_lib" {
    kind = "shared"
    c_std = "c11"
    cxx_std = "c++20"
    visibility = "hidden"
    sources = prefix("src", ["api.c", "bridge.cpp"]) + ["src/drop.c"]
    deps = [#core]
    package_deps = ["dep-pkg"]

    when {
      match = os in ["linux", "macos"]
      remove_sources = ["src/drop.c"]
      defines = ["DEMO_POSIX=1"]
      sys_libs = ["pthread"]
    }

    when {
      match = os == "windows" && compiler == "msvc"
      defines = ["DEMO_MSVC=1"]
      ldflags = ["/EXPORT:demo_init"]
      package_deps = ["win-extra:helper"]
    }
  }
}
';
		var linuxEnv = makeEnv(tmpRoot, new Target(TargetOs.Linux, TargetArch.X64, TargetAbi.Gnu),
			BuildProfile.Release);
		var linuxModel = NativeHxonModel.parseText(Paths.join([tmpRoot, "native.hxon"]), tmpRoot, hxon, linuxEnv,
			"gcc");
		var closure = linuxModel.orderedClosure("demo_lib");
		expectEqual(closure.length, 2, "linux closure length");
		expectEqual(closure[0].name, "core", "closure dependency first");
		expectEqual(closure[1].name, "demo_lib", "closure root second");
		expectEqual(closure[0].sources.join(","), "src/core.c", "list subtraction in let");
		expectEqual(closure[0].staticSymbols ?? "", "^demo_", "static_symbols field");
		expectEqual(closure[1].sources.join(","), "src/api.c,src/bridge.cpp", "prefix + list concat + remove_sources");
		expectEqual(closure[1].packageDeps.join(","), "dep-pkg", "linux package_deps");
		expectEqual(linuxModel.effectiveIncludes(closure[1]).join(","), "include", "transitive public_includes");
		var linuxDefs = linuxModel.effectiveDefines(closure[1]);
		expect(linuxDefs.indexOf("DEMO_POSIX=1") >= 0 && linuxDefs.indexOf("DEMO_CORE=1") >= 0,
			"transitive public_defines + when defines");

		var winEnv = makeEnv(tmpRoot, new Target(TargetOs.Windows, TargetArch.X64, TargetAbi.Msvc), BuildProfile.Debug);
		var winModel = NativeHxonModel.parseText(Paths.join([tmpRoot, "native.hxon"]), tmpRoot, hxon, winEnv, "msvc");
		var winTarget = winModel.target("demo_lib");
		expect(winTarget != null, "windows target present");
		if (winTarget != null) {
			expectEqual(winTarget.sources.join(","), "src/api.c,src/bridge.cpp,src/drop.c", "windows keeps src/drop.c");
			expectEqual(winTarget.defines.join(","), "DEMO_MSVC=1", "windows msvc overlay defines");
			expectEqual(winTarget.ldflags.join(","), "/EXPORT:demo_init", "windows msvc overlay ldflags");
			expectEqual(winTarget.packageDeps.join(","), "dep-pkg,win-extra:helper", "windows overlay package_deps");
		}
	}

	static function testModelErrors(tmpRoot:String):Void {
		var env = makeEnv(tmpRoot, new Target(TargetOs.Linux, TargetArch.X64, TargetAbi.Gnu), BuildProfile.Debug);
		var cyclic =
			'
native {
  target "a" #a { kind = "static" deps = [#b] }
  target "b" #b { kind = "static" deps = [#a] }
}
';
		var threwCycle = false;
		try {
			var model = NativeHxonModel.parseText(Paths.join([tmpRoot, "cycle.hxon"]), tmpRoot, cyclic, env, "gcc");
			model.orderedClosure("a");
		} catch (_:UsageError) {
			threwCycle = true;
		}
		expect(threwCycle, "expected UsageError on target dependency cycle");

		var badKind = 'native { target "x" { kind = "bogus" } }';
		var threwKind = false;
		try {
			NativeHxonModel.parseText(Paths.join([tmpRoot, "bad.hxon"]), tmpRoot, badKind, env, "gcc");
		} catch (_:UsageError) {
			threwKind = true;
		}
		expect(threwKind, "expected UsageError on invalid target kind");
	}

	static function testNinjaGenerationLinuxAndWindows(tmpRoot:String):Void {
		var hxon =
			'
native {
  target "base" #base {
    kind = "static"
    c_std = "c11"
    sources = ["src/base.c"]
    public_includes = ["inc"]
    public_defines = ["BASE_API=1"]
  }
  target "app_mod" {
    kind = "shared"
    c_std = "c11"
    cxx_std = "c++20"
    visibility = "hidden"
    sources = ["src/mod.cpp"]
    deps = [#base]
    sys_libs = ["pthread", "m"]
  }
  target "icon_res" {
    kind = "shared"
    sources = ["windows/icon.rc"]
    ldflags = ["/NOENTRY"]
  }
}
';
		var linuxTarget = new Target(TargetOs.Linux, TargetArch.X64, TargetAbi.Gnu);
		var linuxEnv = makeEnv(tmpRoot, linuxTarget, BuildProfile.Release);
		var linuxModel = NativeHxonModel.parseText(Paths.join([tmpRoot, "native.hxon"]), tmpRoot, hxon, linuxEnv,
			"gcc");
		var linuxOut = NativeHxonNinja.generate(linuxModel, linuxModel.orderedClosure("app_mod"),
			requireTarget(linuxModel, "app_mod"), "app_mod", ["app_mod"], "demo-pkg",
			Paths.join([tmpRoot, "out-linux"]),
			Paths.join([tmpRoot, "build-linux"]), linuxEnv, tmpRoot, false, null, null, [
				"-ffunction-sections",
				"-fdata-sections"
			]);
		expectContains(linuxOut.content, "-std=gnu11", "linux maps c11 -> gnu11");
		expectContains(linuxOut.content, "-std=gnu++20", "linux maps c++20 -> gnu++20");
		expectContains(linuxOut.content, "-fPIC", "linux uses -fPIC");
		expectContains(linuxOut.content, "-fvisibility=hidden", "linux honors visibility=hidden");
		expectContains(linuxOut.content, "-ffunction-sections -fdata-sections", "extraCompileFlags appended");
		expectContains(linuxOut.content, ": link_shared_cxx ", "cpp target links with link_shared_cxx");
		expectContains(linuxOut.content, "-pthread -lm", "sys_libs formatting on linux");
		expectContains(linuxOut.content, "libbase.a", "static dep archive linked into shared target");

		var winTarget = new Target(TargetOs.Windows, TargetArch.X64, TargetAbi.Msvc);
		var winEnv = makeEnv(tmpRoot, winTarget, BuildProfile.Release);
		var winModel = NativeHxonModel.parseText(Paths.join([tmpRoot, "native.hxon"]), tmpRoot, hxon, winEnv, "msvc");
		var winResOut = NativeHxonNinja.generate(winModel, winModel.orderedClosure("icon_res"),
			requireTarget(winModel, "icon_res"), "icon_res", ["icon_res"], "icon-pkg",
			Paths.join([tmpRoot, "out-win"]),
			Paths.join([tmpRoot, "build-win"]), winEnv, tmpRoot, false, null);
		expectContains(winResOut.content, "rule rc", "msvc rc rule emitted");
		expectContains(winResOut.content, ": rc ", "rc source compiled with rc rule");
		expectContains(winResOut.content, ": link_resource_dll ", "resource-only dll uses link_resource_dll");
		expectNotContains(winResOut.content, "  implib = ", "resource-only dll omits implib");
		expectContains(winResOut.content, "/NOENTRY", "resource-only ldflags preserved");

		var winAppOut = NativeHxonNinja.generate(winModel, winModel.orderedClosure("app_mod"),
			requireTarget(winModel, "app_mod"), "app_mod", ["app_mod"], "demo-pkg",
			Paths.join([tmpRoot, "out-win-app"]),
			Paths.join([tmpRoot, "build-win-app"]), winEnv, tmpRoot, false, null);
		expectContains(winAppOut.content, "/MD /O2 /DNDEBUG /Z7 /std:c11 /experimental:c11atomics",
			"msvc release c11 flags");
		expectContains(winAppOut.content, "  implib = ", "msvc normal shared dll emits implib");
	}

	static function testCrossPackageExportsInNinja(tmpRoot:String):Void {
		var hxon =
			'
native {
  target "consumer" {
    kind = "shared"
    c_std = "c11"
    sources = ["src/consumer.c"]
    package_deps = ["provider-a", "provider-b:core_static"]
  }
}
';
		var linuxTarget = new Target(TargetOs.Linux, TargetArch.X64, TargetAbi.Gnu);
		var linuxEnv = makeEnv(tmpRoot, linuxTarget, BuildProfile.Release);
		var model = NativeHxonModel.parseText(Paths.join([tmpRoot, "native.hxon"]), tmpRoot, hxon, linuxEnv, "gcc");
		var extShared:NativeHxonTargetExport = {
			packageName: "provider-a",
			targetName: "provider_a",
			kind: "shared",
			linkFile: Paths.join([tmpRoot, "ext-a", "libprovider_a.so"]),
			runtimeFile: Paths.join([tmpRoot, "ext-a", "libprovider_a.so"]),
			publicIncludes: [Paths.join([tmpRoot, "ext-a", "include"])],
			publicDefines: ["PROVIDER_A=1"],
			sysLibs: [],
			usesCxx: false,
			staticSymbols: null,
			actionIds: []
		};
		var extStatic:NativeHxonTargetExport = {
			packageName: "provider-b",
			targetName: "core_static",
			kind: "static",
			linkFile: Paths.join([tmpRoot, "ext-b", "libcore_static.a"]),
			runtimeFile: null,
			publicIncludes: [Paths.join([tmpRoot, "ext-b", "include"])],
			publicDefines: ["PROVIDER_B_STATIC=1"],
			sysLibs: ["dl"],
			usesCxx: true,
			staticSymbols: null,
			actionIds: []
		};
		var extMap:Map<String, Array<NativeHxonTargetExport>> = ["consumer" => [extShared, extStatic]];
		var generated = NativeHxonNinja.generate(model, model.orderedClosure("consumer"),
			requireTarget(model, "consumer"), "consumer", ["consumer"], "consumer-pkg",
			Paths.join([tmpRoot, "out-consumer"]),
			Paths.join([tmpRoot, "build-consumer"]), linuxEnv, tmpRoot, false, null, extMap);
		expectContains(generated.content, "-DPROVIDER_A=1", "cross-package shared public_defines");
		expectContains(generated.content, "-DPROVIDER_B_STATIC=1", "cross-package static public_defines");
		expectContains(generated.content, Paths.join([tmpRoot, "ext-a", "include"]), "cross-package shared include");
		expectContains(generated.content, Paths.join([tmpRoot, "ext-b", "include"]), "cross-package static include");
		expectContains(generated.content, "libprovider_a.so", "cross-package shared linked");
		expectContains(generated.content, "libcore_static.a", "cross-package static linked");
		expectContains(generated.content, "-Wl,-rpath-link,", "linux rpath-link for cross-package shared dep");
		expectContains(generated.content, ": link_shared_cxx ", "static C++ dep upgrades consumer linker to cxx");
		expectContains(generated.content, "-ldl", "static dep sys_libs propagated to consumer");
	}

	static function testCMakeGeneration(tmpRoot:String):Void {
		var hxon =
			'
native {
  target "core" #core {
    kind = "static"
    c_std = "c11"
    sources = ["src/core.c"]
    public_includes = ["include"]
    public_defines = ["CORE_API=1"]
    static_symbols = "^core_"
  }
  target "demo_mod" {
    kind = "shared"
    c_std = "c11"
    cxx_std = "c++20"
    visibility = "hidden"
    sources = ["src/api.c", "src/bridge.cpp"]
    cflags = ["-Wall"]
    cxxflags = ["-fno-exceptions"]
    deps = [#core]
    package_deps = ["ext-pkg", "ext-other:helper"]
    sys_libs = ["pthread", "m"]
  }
  target "icon_dll" #icon {
    kind = "shared"
    enabled = os == "windows"
    sources = ["windows/app.rc"]
    when { match = compiler == "msvc" ldflags = ["/NOENTRY"] }
  }
  target "bundle_stamp" {
    kind = "stamp"
    deps = [#icon]
  }
}
';
		var linuxTarget = new Target(TargetOs.Linux, TargetArch.X64, TargetAbi.Gnu),
			linuxEnv = makeEnv(tmpRoot, linuxTarget, BuildProfile.Release),
			linuxModel = NativeHxonModel.parseText(Paths.join([tmpRoot, "native.hxon"]), tmpRoot, hxon, linuxEnv,
				"gcc");
		var linuxCmake = NativeHxonCMake.generate(linuxModel, linuxModel.orderedClosure("demo_mod"),
			requireTarget(linuxModel, "demo_mod"), "demo_lib", "demo-pkg", linuxTarget, tmpRoot, [
				"ext-pkg" => "ext_root"
			]);
		expectContains(linuxCmake, "project(demo_pkg LANGUAGES C CXX)", "linux cmake project with CXX");
		expectContains(linuxCmake, "find_package(Threads REQUIRED)", "linux cmake finds Threads for pthread");
		expectContains(linuxCmake, "add_library(core STATIC", "static target emitted");
		expectContains(linuxCmake, "POSITION_INDEPENDENT_CODE ON", "static target sets PIC");
		expectContains(linuxCmake, 'HAXEON_STATIC_SYMBOLS "^core_"', "static_symbols property emitted");
		expectContains(linuxCmake, "add_library(demo_mod SHARED", "shared target emitted");
		expectContains(linuxCmake, 'OUTPUT_NAME "demo_lib"', "primaryLibrary sets OUTPUT_NAME");
		expectContains(linuxCmake, "add_library(demo_lib ALIAS demo_mod)", "primaryLibrary alias emitted");
		expectContains(linuxCmake, "C_VISIBILITY_PRESET hidden", "hidden visibility emitted");
		expectContains(linuxCmake, "target_compile_features(demo_mod PRIVATE c_std_11 cxx_std_20)",
			"c/cxx standards emitted");
		expectContains(linuxCmake, '"$<$<COMPILE_LANGUAGE:C>:-Wall>"', "C-only cflags generator expression");
		expectContains(linuxCmake, '"$<$<COMPILE_LANGUAGE:CXX>:-fno-exceptions>"',
			"CXX-only cxxflags generator expression");
		expectContains(linuxCmake, "target_link_libraries(demo_mod PRIVATE core ext_root helper Threads::Threads",
			"deps, package_deps, and Threads linked");

		var winTarget = new Target(TargetOs.Windows, TargetArch.X64, TargetAbi.Msvc),
			winEnv = makeEnv(tmpRoot, winTarget, BuildProfile.Release),
			winModel = NativeHxonModel.parseText(Paths.join([tmpRoot, "native.hxon"]), tmpRoot, hxon, winEnv, "msvc"),
			winCmake = NativeHxonCMake.generate(winModel, winModel.orderedClosure("bundle_stamp"),
				requireTarget(winModel, "bundle_stamp"), null, "icon-pkg", winTarget, tmpRoot);
		expectContains(winCmake, "LINKER_LANGUAGE C", "resource-only dll sets LINKER_LANGUAGE C");
		expectContains(winCmake, "add_custom_target(bundle_stamp)", "stamp uses add_custom_target on desktop");
		expectContains(winCmake, "add_dependencies(bundle_stamp icon_dll)", "stamp depends on enabled icon_dll");

		var wasmTarget = new Target(TargetOs.Wasm, TargetArch.Wasm32, TargetAbi.Wasm),
			wasmEnv = makeEnv(tmpRoot, wasmTarget, BuildProfile.Release),
			wasmModel = NativeHxonModel.parseText(Paths.join([tmpRoot, "native.hxon"]), tmpRoot, hxon, wasmEnv,
				"emcc"),
			wasmCmake = NativeHxonCMake.generate(wasmModel, wasmModel.orderedClosure("demo_mod"),
				requireTarget(wasmModel, "demo_mod"), "demo_lib", "demo-pkg", wasmTarget, tmpRoot);
		expectContains(wasmCmake, "add_library(demo_mod STATIC", "wasm converts shared target to STATIC");
		expectNotContains(wasmCmake, "Threads::Threads", "wasm omits desktop Threads link");
	}

	static function testNativeHxonVariants(tmpRoot:String):Void {
		var pkgDir = Paths.join([tmpRoot, "variant-pkg"]),
			manifestPath = Paths.join([pkgDir, "haxeon.toml"]);
		HostFiles.createDirectory(pkgDir);
		HostFiles.writeText(manifestPath,
			'
[package]
name = "variant-demo"

[native]
features = ["full", "headless"]
hxon = { target = "demo_full", library = "demo" }

[native.variants.headless]
features = ["headless"]
platforms = ["linux", "macos", "windows"]
hxon = { file = "headless.hxon", target = "demo_headless", library = "demo" }
');
		var manifest = PackageManifest.parse(manifestPath, HostFiles.readText(manifestPath)),
			native = manifest.native;
		expect(native != null, "variant manifest has native section");
		if (native != null) {
			expectEqual(native.variantFor(["headless"], "linux") ?? "", "headless",
				"variantFor selects hxon headless variant");
			var variant = native.variants.get("headless");
			expect(variant != null && variant.hxon != null && variant.cmake == null, "variant carries hxon only");
			if (variant != null) {
				var switched = native.withVariant(variant);
				expect(switched.hxon != null, "withVariant switches native.hxon");
				if (switched.hxon != null) {
					expectEqual(switched.hxon.file, "headless.hxon", "variant hxon file");
					expectEqual(switched.hxon.target, "demo_headless", "variant hxon target");
				}
			}
		}

		// Reject combining cmake and hxon in one variant.
		var badPath = Paths.join([pkgDir, "bad.toml"]);
		HostFiles.writeText(badPath,
			'
[package]
name = "bad-variant"

[native]
hxon = { target = "demo", library = "demo" }

[native.variants.both]
cmake = { source = "c", target = "demo" }
hxon = { target = "demo" }
');
		var threw = false;
		try {
			PackageManifest.parse(badPath, HostFiles.readText(badPath));
		} catch (_:UsageError) {
			threw = true;
		}
		expect(threw, "expected UsageError when variant combines cmake and hxon");
	}

	static function testStaticSymbols(tmpRoot:String):Void {
		// Build a synthetic 32-bit GNU/MSVC ar archive symbol index (`!<arch>\n/ `)
		var syms32 = ["alpha_fn", "_ZN3foo3barEv", "beta_fn", "haxeon_cxx_thunk_last_error"];
		var archive32 = makeSyntheticArchive(syms32, false);
		var parsed32 = NativeStaticSymbols.parseArchiveIndex(archive32, "test32.a");
		expectEqual(parsed32.join(","), "alpha_fn,beta_fn,haxeon_cxx_thunk_last_error",
			"32-bit archive index skips C++ mangled symbol");

		// Build a synthetic 64-bit GNU ar symbol index (`!<arch>\n/SYM64/`)
		var archive64 = makeSyntheticArchive(["gamma_fn", "__Z4nopev", "delta_fn"], true);
		var parsed64 = NativeStaticSymbols.parseArchiveIndex(archive64, "test64.a");
		expectEqual(parsed64.join(","), "gamma_fn,delta_fn", "64-bit /SYM64/ archive index parsed");

		var nativesTxt = "c mylib beta_fn\nc otherlib unused_fn\n";
		var filtered = NativeStaticSymbols.filterSymbols(parsed32, "mylib", nativesTxt, "^alpha_");
		expectEqual(filtered.join(","), "alpha_fn,beta_fn,haxeon_cxx_thunk_last_error",
			"filterSymbols keeps natives.txt matches, pattern matches, and thunk error helper sorted");

		var openFiltered = NativeStaticSymbols.filterSymbols(["z_fn", "a_fn", "a_fn"], "mylib", "open\n", null);
		expectEqual(openFiltered.join(","), "a_fn,z_fn", "open retains all unique symbols sorted");

		var symC = NativeStaticSymbols.renderLibrarySymbolsC("my-lib", filtered);
		expectContains(symC, "void haxeon_register_static_my_lib( void )", "sanitized register function name");
		expectContains(symC, '{ "alpha_fn", (void *)alpha_fn }', "symbol table entry");
		expectContains(symC, 'static haxeon_native_static_library library = { "my-lib", symbols, 3, 0 };',
			"symbol count and library name");

		var regC = NativeStaticSymbols.renderRegistryC(["my-lib"]);
		expectContains(regC, "void hlc_register_static_libraries( void )", "registry entrypoint");
		expectContains(regC, "haxeon_register_static_my_lib();", "registry calls library init");
	}

	static function testAotNinjaBuilder(tmpRoot:String):Void {
		var fakeSdk = Paths.join([tmpRoot, "fake-sdk"]);
		var linuxTarget = new Target(TargetOs.Linux, TargetArch.X64, TargetAbi.Gnu);
		var winTarget = new Target(TargetOs.Windows, TargetArch.X64, TargetAbi.Msvc);
		HostFiles.createDirectory(Paths.join([fakeSdk, "lib", linuxTarget.toString()]));
		HostFiles.createDirectory(Paths.join([fakeSdk, "lib", winTarget.toString()]));
		HostFiles.createDirectory(Paths.join([fakeSdk, "include"]));
		HostFiles.createDirectory(Paths.join([fakeSdk, "src"]));
		HostFiles.writeText(Paths.join([fakeSdk, "lib", linuxTarget.toString(), "libffi.a"]), "");
		var cDir = Paths.join([tmpRoot, "gen-c"]);
		HostFiles.createDirectory(cDir);
		HostFiles.writeText(Paths.join([cDir, "main.c"]), "int main(void) { return 0; }\n");
		HostFiles.writeText(Paths.join([cDir, "natives.txt"]), "c mylib beta_fn\n");

		var linuxRel = AotNinjaBuilder.generate({
			sdk: fakeSdk,
			target: linuxTarget,
			cSourcesDir: cDir,
			buildDir: Paths.join([tmpRoot, "aot-linux-rel"]),
			outputExecutable: Paths.join([tmpRoot, "aot-linux-rel", "bin", "demo"]),
			exports: false,
			development: false,
			compilerOverride: "gcc",
			extraSources: [Paths.join([tmpRoot, "static", "mylib-symbols.c"])],
			extraStaticLibs: [Paths.join([tmpRoot, "static", "libmylib.a"])],
			extraSysLibs: ["z"],
			extraDefines: ["HLC_STATIC_LIBRARIES"],
			usesCxx: true
		});
		expectContains(linuxRel, "-DHLC_STATIC_LIBRARIES", "static define added to AOT compile flags");
		expectContains(linuxRel, "mylib-symbols.c.o: cc", "extra static symbol source compiled");
		expectContains(linuxRel, "libmylib.a", "extra static library linked");
		expectContains(linuxRel, "-lz", "extra sysLib linked");
		expectContains(linuxRel, "linker = g++", "usesCxx switches GCC AOT linker to g++");
		expectContains(linuxRel, "-Wl,--as-needed", "Linux release uses --as-needed");
		expectContains(linuxRel, "-Wl,--gc-sections", "non-export release uses gc-sections");
		expectContains(linuxRel, "-fno-plt", "Linux x64 release uses -fno-plt");
		expectNotContains(linuxRel, "hlc_stack.c", "release omits hlc_stack.c");
		expectNotContains(linuxRel, "hlc_stack_symbols.c", "release omits hlc_stack_symbols.c");
		expectNotContains(linuxRel, "hlc_stack_dwarf.c", "release omits hlc_stack_dwarf.c");
		expectNotContains(linuxRel, "hlc_stack_unwind.c", "release omits hlc_stack_unwind.c");

		var linuxDev = AotNinjaBuilder.generate({
			sdk: fakeSdk,
			target: linuxTarget,
			cSourcesDir: cDir,
			buildDir: Paths.join([tmpRoot, "aot-linux-dev"]),
			outputExecutable: Paths.join([tmpRoot, "aot-linux-dev", "bin", "demo"]),
			exports: true,
			development: true,
			compilerOverride: "clang"
		});
		expectContains(linuxDev, "-DHLC_EXACT_FRAMES", "dev build sets HLC_EXACT_FRAMES");
		expectContains(linuxDev, "hlc_stack.c", "dev build compiles hlc_stack.c");
		expectContains(linuxDev, "hlc_stack_symbols.c", "dev build compiles hlc_stack_symbols.c");
		expectContains(linuxDev, "hlc_stack_dwarf.c", "dev build compiles hlc_stack_dwarf.c");
		expectContains(linuxDev, "hlc_stack_unwind.c", "dev build compiles hlc_stack_unwind.c");
		expectContains(linuxDev, "-Wl,--export-dynamic", "exports sets --export-dynamic");
		expectContains(linuxDev, "-Wl,--whole-archive", "exports uses --whole-archive for libhl-aot");

		var winRel = AotNinjaBuilder.generate({
			sdk: fakeSdk,
			target: winTarget,
			cSourcesDir: cDir,
			buildDir: Paths.join([tmpRoot, "aot-win-rel"]),
			outputExecutable: Paths.join([tmpRoot, "aot-win-rel", "bin", "demo.exe"]),
			exports: true,
			development: false,
			compilerOverride: "cl"
		});
		expectContains(winRel, "deps = msvc", "msvc AOT uses deps = msvc");
		expectContains(winRel, "/STACK:8388608", "msvc AOT sets 8MiB stack");
		expectContains(winRel, "/WHOLEARCHIVE:", "msvc exports uses /WHOLEARCHIVE");

		// When the SDK ships precompiled libhaxeon-aot-main.a and no custom defines/flags/override are set,
		// release builds link it directly instead of recompiling haxeon_app.c and hlc_main.c.
		HostFiles.writeText(Paths.join([fakeSdk, "lib", linuxTarget.toString(), "libhaxeon-aot-main.a"]), "");
		var linuxPrebuiltMain = AotNinjaBuilder.generate({
			sdk: fakeSdk,
			target: linuxTarget,
			cSourcesDir: cDir,
			buildDir: Paths.join([tmpRoot, "aot-linux-prebuilt-main"]),
			outputExecutable: Paths.join([tmpRoot, "aot-linux-prebuilt-main", "bin", "demo"]),
			exports: false,
			development: false
		});
		expectContains(linuxPrebuiltMain, "libhaxeon-aot-main.a", "release links prebuilt libhaxeon-aot-main.a");
		expectNotContains(linuxPrebuiltMain, "hlc_main.c.o: cc", "prebuilt main skips compiling hlc_main.c");
		expectNotContains(linuxPrebuiltMain, "haxeon_app.c.o: cc", "prebuilt main skips compiling haxeon_app.c");
	}

	/**
	 * Cross-platform link-flag contracts for prebuilt `haxeon-aot-main` archives:
	 * - Windows MSVC release MUST wrap `haxeon-aot-main.lib` with `/WHOLEARCHIVE:` (quoted when spaces/parens exist)
	 *   so `link.exe` sees `wmain`/`wWinMain` and does not fail with `LNK1561`.
	 * - Development, optimized-debug (`fullDebugInfo`), and custom-define builds MUST compile `haxeon_app.c` and
	 *   `hlc_main.c` directly instead of linking the prebuilt archive.
	 * - Linux and macOS release link `libhaxeon-aot-main.a` directly without whole-archive / force-load.
	 */
	static function testAotPrebuiltMainContracts(tmpRoot:String):Void {
		var savedCc = Environment.variable("CC"),
			savedToolchain = Environment.variable("HAXEON_TOOLCHAIN");
		function restoreEnv():Void {
			for (name => value in ["CC" => savedCc, "HAXEON_TOOLCHAIN" => savedToolchain])
				if (value == null)
					Environment.removeVariable(name);
				else
					Environment.setVariable(name, value);
		}
		Environment.removeVariable("CC");
		Environment.removeVariable("HAXEON_TOOLCHAIN");
		try {
			var cDir = Paths.join([tmpRoot, "gen-c"]),
				winTarget = new Target(TargetOs.Windows, TargetArch.X64, TargetAbi.Msvc),
				linuxTarget = new Target(TargetOs.Linux, TargetArch.X64, TargetAbi.Gnu),
				macTarget = new Target(TargetOs.MacOS, TargetArch.Arm64, TargetAbi.Darwin),
				sdk = Paths.join([tmpRoot, "prebuilt-sdk"]),
				spacedSdk = Paths.join([tmpRoot, "Program Files (x86)", "haxeon sdk"]);

			for (root in [sdk, spacedSdk]) {
				HostFiles.createDirectory(Paths.join([root, "include"]));
				HostFiles.createDirectory(Paths.join([root, "src"]));
				for (target in [winTarget, linuxTarget, macTarget])
					HostFiles.createDirectory(Paths.join([root, "lib", target.toString()]));
			}
			var winMain = Paths.join([sdk, "lib", winTarget.toString(), "haxeon-aot-main.lib"]),
				winMainSpaced = Paths.join([spacedSdk, "lib", winTarget.toString(), "haxeon-aot-main.lib"]),
				winAotSpaced = Paths.join([spacedSdk, "lib", winTarget.toString(), "hl-aot.lib"]),
				linuxMain = Paths.join([sdk, "lib", linuxTarget.toString(), "libhaxeon-aot-main.a"]),
				macMain = Paths.join([sdk, "lib", macTarget.toString(), "libhaxeon-aot-main.a"]);
			for (file in [winMain, winMainSpaced, linuxMain, macMain])
				HostFiles.writeText(file, "");

			// Windows MSVC release (no spaces): /WHOLEARCHIVE:<path>, skips compiling haxeon_app.c and hlc_main.c.
			var winRelease = AotNinjaBuilder.generate({
				sdk: sdk,
				target: winTarget,
				cSourcesDir: cDir,
				buildDir: Paths.join([tmpRoot, "aot-contract-win-rel"]),
				outputExecutable: Paths.join([tmpRoot, "aot-contract-win-rel", "demo.exe"]),
				exports: false,
				development: false
			});
			expectContains(winRelease, '/WHOLEARCHIVE:$winMain',
				"msvc release links haxeon-aot-main.lib with /WHOLEARCHIVE:");
			expectNotContains(winRelease, "hlc_main.c.obj: cc",
				"msvc release prebuilt main skips compiling hlc_main.c");
			expectNotContains(winRelease, "haxeon_app.c.obj: cc",
				"msvc release prebuilt main skips compiling haxeon_app.c");
			expectNotContains(winRelease,
				"/WHOLEARCHIVE:" + Paths.join([sdk, "lib", winTarget.toString(), "hl-aot.lib"]),
				"msvc non-export release does not whole-archive hl-aot.lib");

			// Windows MSVC release with spaces & parentheses in SDK path: whole /WHOLEARCHIVE: argument is double-quoted.
			var winSpaced = AotNinjaBuilder.generate({
				sdk: spacedSdk,
				target: winTarget,
				cSourcesDir: cDir,
				buildDir: Paths.join([tmpRoot, "aot-contract-win-spaced"]),
				outputExecutable: Paths.join([tmpRoot, "aot-contract-win-spaced", "demo.exe"]),
				exports: true,
				development: false
			});
			expectContains(winSpaced, '"/WHOLEARCHIVE:$winMainSpaced"',
				"msvc spaced SDK quotes /WHOLEARCHIVE:haxeon-aot-main.lib");
			expectContains(winSpaced, '"/WHOLEARCHIVE:$winAotSpaced"',
				"msvc spaced SDK exports quotes /WHOLEARCHIVE:hl-aot.lib");

			// Windows MSVC development, optimized-debug, and custom-define builds compile hlc_main.c directly.
			for (variant in [
				{
					name: "development",
					development: true,
					fullDebugInfo: false,
					extraDefines: null
				},
				{
					name: "optimized-debug",
					development: false,
					fullDebugInfo: true,
					extraDefines: null
				},
				{
					name: "custom-define",
					development: false,
					fullDebugInfo: false,
					extraDefines: ["HLC_STATIC_LIBRARIES"]
				}
			]) {
				var ninja = AotNinjaBuilder.generate({
					sdk: sdk,
					target: winTarget,
					cSourcesDir: cDir,
					buildDir: Paths.join([tmpRoot, 'aot-contract-win-${variant.name}']),
					outputExecutable: Paths.join([tmpRoot, 'aot-contract-win-${variant.name}', "demo.exe"]),
					exports: false,
					development: variant.development,
					fullDebugInfo: variant.fullDebugInfo,
					extraDefines: variant.extraDefines
				});
				expectContains(ninja, "haxeon_app.c.obj: cc", 'msvc ${variant.name} compiles haxeon_app.c');
				expectContains(ninja, "hlc_main.c.obj: cc", 'msvc ${variant.name} compiles hlc_main.c');
				expectNotContains(ninja, "haxeon-aot-main.lib",
					'msvc ${variant.name} omits prebuilt haxeon-aot-main.lib');
				expectNotContains(ninja, "/WHOLEARCHIVE:", 'msvc ${variant.name} non-export omits /WHOLEARCHIVE:');
			}

			// Linux release links libhaxeon-aot-main.a directly; dev and custom-define compile hlc_main.c directly.
			var linuxRelease = AotNinjaBuilder.generate({
				sdk: sdk,
				target: linuxTarget,
				cSourcesDir: cDir,
				buildDir: Paths.join([tmpRoot, "aot-contract-linux-rel"]),
				outputExecutable: Paths.join([tmpRoot, "aot-contract-linux-rel", "demo"]),
				exports: false,
				development: false
			});
			expectContains(linuxRelease, linuxMain, "linux release links libhaxeon-aot-main.a");
			expectNotContains(linuxRelease, "-Wl,--whole-archive", "linux non-export release omits --whole-archive");
			expectNotContains(linuxRelease, "hlc_main.c.o: cc", "linux release prebuilt main skips hlc_main.c");
			expectNotContains(linuxRelease, "haxeon_app.c.o: cc", "linux release prebuilt main skips haxeon_app.c");

			var linuxCustom = AotNinjaBuilder.generate({
				sdk: sdk,
				target: linuxTarget,
				cSourcesDir: cDir,
				buildDir: Paths.join([tmpRoot, "aot-contract-linux-custom"]),
				outputExecutable: Paths.join([tmpRoot, "aot-contract-linux-custom", "demo"]),
				exports: false,
				development: false,
				extraDefines: ["HLC_STATIC_LIBRARIES"]
			});
			expectContains(linuxCustom, "hlc_main.c.o: cc", "linux custom define compiles hlc_main.c");
			expectNotContains(linuxCustom, "libhaxeon-aot-main.a", "linux custom define omits libhaxeon-aot-main.a");

			// macOS release links libhaxeon-aot-main.a directly (with or without exports); dev/custom compile hlc_main.c.
			var macRelease = AotNinjaBuilder.generate({
				sdk: sdk,
				target: macTarget,
				cSourcesDir: cDir,
				buildDir: Paths.join([tmpRoot, "aot-contract-mac-rel"]),
				outputExecutable: Paths.join([tmpRoot, "aot-contract-mac-rel", "demo"]),
				exports: false,
				development: false
			});
			expectContains(macRelease, macMain, "macos release links libhaxeon-aot-main.a");
			expectNotContains(macRelease, "-Wl,-force_load,", "macos non-export release omits -force_load");
			expectNotContains(macRelease, "hlc_main.c.o: cc", "macos release prebuilt main skips hlc_main.c");
			expectNotContains(macRelease, "haxeon_app.c.o: cc", "macos release prebuilt main skips haxeon_app.c");

			var macExports = AotNinjaBuilder.generate({
				sdk: sdk,
				target: macTarget,
				cSourcesDir: cDir,
				buildDir: Paths.join([tmpRoot, "aot-contract-mac-exp"]),
				outputExecutable: Paths.join([tmpRoot, "aot-contract-mac-exp", "demo"]),
				exports: true,
				development: false
			});
			expectContains(macExports, macMain, "macos exports release links libhaxeon-aot-main.a");
			expectContains(macExports,
				"-Wl,-force_load," + Paths.join([sdk, "lib", macTarget.toString(), "libhl-aot.a"]),
				"macos exports force-loads libhl-aot.a");
			expectNotContains(macExports, '-Wl,-force_load,$macMain',
				"macos exports does not force-load libhaxeon-aot-main.a");

			var macDev = AotNinjaBuilder.generate({
				sdk: sdk,
				target: macTarget,
				cSourcesDir: cDir,
				buildDir: Paths.join([tmpRoot, "aot-contract-mac-dev"]),
				outputExecutable: Paths.join([tmpRoot, "aot-contract-mac-dev", "demo"]),
				exports: false,
				development: true
			});
			expectContains(macDev, "haxeon_app.c.o: cc", "macos dev compiles haxeon_app.c");
			expectContains(macDev, "hlc_main.c.o: cc", "macos dev compiles hlc_main.c");
			expectNotContains(macDev, "libhaxeon-aot-main.a", "macos dev omits libhaxeon-aot-main.a");
		} catch (error:Exception) {
			restoreEnv();
			throw error;
		}
		restoreEnv();
	}

	/** MSVC links are named by path: a bare `link` under Git Bash is GNU coreutils'. Uses `testAotNinjaBuilder`'s tree. */
	static function testMsvcLinker(tmpRoot:String):Void {
		var root = Paths.join([tmpRoot, "Program Files (x86)"]),
			tools = Paths.join([root, "MSVC", "14.0"]),
			host = MsvcEnvironment.archName(MsvcEnvironment.hostArch()) ?? "x64",
			toolsBin = Paths.join([tools, "bin", "Host" + host, "x64"]),
			clBin = Paths.join([root, "cl bin"]),
			llvmBin = Paths.join([root, "LLVM", "bin"]),
			gnuBin = Paths.join([root, "usr", "bin"]),
			windows = new Target(TargetOs.Windows, TargetArch.X64, TargetAbi.Msvc);
		for (file in [
			Paths.join([toolsBin, "link.exe"]),
			Paths.join([clBin, "cl.exe"]),
			Paths.join([clBin, "link.exe"]),
			Paths.join([llvmBin, "clang-cl.exe"]),
			Paths.join([llvmBin, "lld-link.exe"]),
			Paths.join([gnuBin, "link.exe"])
		]) {
			HostFiles.createDirectory(Paths.directory(file));
			HostFiles.writeText(file, "");
		}

		function expectLinker(compiler:String, linker:String, label:String):Void {
			var ninja = AotNinjaBuilder.generate({
				sdk: Paths.join([tmpRoot, "fake-sdk"]),
				target: windows,
				cSourcesDir: Paths.join([tmpRoot, "gen-c"]),
				buildDir: Paths.join([tmpRoot, "aot-linker"]),
				outputExecutable: Paths.join([tmpRoot, "aot-linker", "demo.exe"]),
				exports: false,
				development: false,
				compilerOverride: compiler
			});
			expectContains(ninja, 'command = $linker /nologo /OUT:', label);
		}
		function quoted(directory:String, name:String):String
			return '"' + Paths.join([directory, name]) + '"';

		var path = Environment.variable("PATH"),
			toolsVariable = Environment.variable("VCToolsInstallDir"),
			separator = HostSystem.isWindows() ? ";" : ":";
		function restore():Void {
			for (name => value in ["PATH" => path, "VCToolsInstallDir" => toolsVariable])
				if (value == null)
					Environment.removeVariable(name);
				else
					Environment.setVariable(name, value);
		}
		try {
			// Git Bash's order: GNU's `link` ahead of MSVC's.
			Environment.setVariable("PATH", [gnuBin, clBin, llvmBin].join(separator));
			Environment.removeVariable("VCToolsInstallDir");
			expectLinker(Paths.join([clBin, "cl.exe"]), quoted(clBin, "link.exe"), "link.exe beside a full cl path");
			expectLinker("cl", quoted(clBin, "link.exe"), "link.exe beside the cl on PATH");
			expectLinker("clang-cl", quoted(clBin, "link.exe"), "clang-cl links with the link.exe beside cl");

			Environment.setVariable("VCToolsInstallDir", tools + "/");
			expectLinker("clang-cl", quoted(toolsBin, "link.exe"), "clang-cl links with the toolset's link.exe");
			expectLinker(Paths.join([clBin, "cl.exe"]), quoted(clBin, "link.exe"),
				"a full cl path wins over the toolset");
			Environment.setVariable("PATH", gnuBin);
			expectLinker("cl", quoted(toolsBin, "link.exe"), "the toolset's link.exe without cl on PATH");

			Environment.removeVariable("VCToolsInstallDir");
			expectLinker(Paths.join([llvmBin, "clang-cl.exe"]), quoted(llvmBin, "lld-link.exe"),
				"lld-link.exe beside clang-cl without MSVC");
			Environment.setVariable("PATH", [gnuBin, llvmBin].join(separator));
			expectLinker("clang-cl", quoted(llvmBin, "lld-link.exe"), "lld-link.exe beside the clang-cl on PATH");
		} catch (error:Exception) {
			restore();
			throw error;
		}
		restore();
	}

	/** Reads what `cmake/static-link` and CMake's file API leave, and links by it. */
	static function testStaticLinkManifest(tmpRoot:String):Void {
		var tree = Paths.join([tmpRoot, "static-link"]),
			archive = Paths.join([tree, "libio.a"]),
			reply = Paths.join([tree, ".cmake", "api", "v1", "reply"]);
		StaticLinkManifest.request(tree);
		expect(HostFiles.exists(Paths.join([tree, ".cmake", "api", "v1", "query", "codemodel-v2"])), "file API query");
		HostFiles.createDirectory(reply);
		HostFiles.writeText(archive, "");
		HostFiles.writeText(Paths.join([tree, "static-link-Release.tsv"]),
			'compiler\tc\t/usr/bin/cc\ncompiler\tcxx\t/usr/bin/c++\nlibrary\tio\t$archive\t^io_\nsource\t/sdk/terminate.cpp\n');
		HostFiles.writeText(Paths.join([reply, "index-1.json"]),
			'{"reply":{"codemodel-v2":{"jsonFile":"model.json"}}}');
		HostFiles.writeText(Paths.join([reply, "model.json"]),
			'{"configurations":[{"name":"Release","targets":[{"name":"${StaticLinkManifest.PROBE}","jsonFile":"probe.json"}]}]}');
		HostFiles.writeText(Paths.join([reply, "probe.json"]), '{"link":{"language":"CXX","commandFragments":['
			+ '{"fragment":"-static-libstdc++","role":"flags"},{"fragment":"","role":"flags"},'
			+ '{"fragment":"libio.a","role":"libraries"},{"fragment":"-lrt","role":"libraries"}]}}');
		var manifest = StaticLinkManifest.read(tree);
		expectEqual(manifest.cxx, "/usr/bin/c++", "C++ compiler");
		expect(manifest.usesCxx, "C++ link");
		expectEqual(manifest.entries[0].pattern ?? "", "^io_", "symbol pattern");
		expectEqual(manifest.flags.join(" "), "-static-libstdc++", "link flags");
		expectEqual(manifest.libraries.join(" "), '$archive -lrt', "libraries in link order, paths made whole");
		expect(manifest.inputs.indexOf(archive) >= 0, "archive is a link input");

		var cDir = Paths.join([tmpRoot, "gen-c"]),
			linux = new Target(TargetOs.Linux, TargetArch.X64, TargetAbi.Gnu),
			ninja = AotNinjaBuilder.generate({
				sdk: Paths.join([tmpRoot, "fake-sdk"]),
				target: linux,
				cSourcesDir: cDir,
				buildDir: Paths.join([tmpRoot, "aot-static"]),
				outputExecutable: Paths.join([tmpRoot, "aot-static", "demo"]),
				exports: false,
				development: false,
				compilerOverride: manifest.cc,
				linkerOverride: manifest.cxx,
				usesCxx: manifest.usesCxx,
				extraSources: manifest.sources,
				extraCompileFlags: ["-Os"],
				extraLinkFlags: manifest.flags,
				extraLinkArguments: manifest.libraries,
				extraLinkInputs: manifest.inputs
			});
		expectContains(ninja, "linker = /usr/bin/c++", "the manifest's C++ driver links");
		expectContains(ninja, "terminate.cpp.o: cxx /sdk/terminate.cpp", "C++ source compiled as C++");
		expectContains(ninja, "-lrt", "system library linked");
		expectContains(ninja, "-static-libstdc++", "link flag passed");
		expectContains(ninja, "-Os", "extra compile flag");
		expectNotContains(ninja, "cxxflags = -std=gnu11", "no C standard for C++");
		expectContains(ninja, "libio.a", "archive linked and watched");
	}

	/**
	 * `NativeCompilerSpec` repeats what `cmake/sdk/HaxeonTarget.cmake` says of a program compiled ahead of time, which the
	 * Ninja builds cannot ask CMake for. Every statement setting one of those variables has to match, in the file's order.
	 */
	static function testCMakeFlagParity(tmpRoot:String):Void {
		var cmake = HostFiles.readText(Paths.join([
			Files.workingDirectory().toString(),
			"cmake",
			"sdk",
			"HaxeonTarget.cmake"
		]));
		expectCMakeValues(cmake, "HAXEON_C_MODULE_OPTIONS", [
			NativeCompilerSpec.AOT_MSVC_FLAGS,
			NativeCompilerSpec.AOT_CLANG_CL_FLAGS,
			NativeCompilerSpec.AOT_GNU_FLAGS,
			NativeCompilerSpec.AOT_GCC_FLAGS,
			NativeCompilerSpec.AOT_GCC_ARM64_FLAGS
		]);
		expectCMakeValues(cmake, "HAXEON_VM_SYSTEM_LIBRARIES", [
			for (os in [TargetOs.Windows, TargetOs.MacOS, TargetOs.Linux])
				NativeCompilerSpec.vmSystemLibraries(os)
		]);

		// What the stack capture and Haxe arithmetic rely on, which both files could lose together.
		for (flag in [
			"-fwrapv",
			"-fno-strict-aliasing",
			"-fno-optimize-sibling-calls",
			"-ffp-contract=off",
			"-fno-math-errno"
		]) {
			expect(NativeCompilerSpec.AOT_GNU_FLAGS.indexOf(flag) >= 0, 'AOT flags keep $flag');
			expect(NativeCompilerSpec.AOT_CLANG_CL_FLAGS.indexOf("/clang:" + flag) >= 0, 'clang-cl flags keep $flag');
		}

		// And the builder passes them to the compiler.
		var fakeSdk = Paths.join([tmpRoot, "fake-sdk"]),
			arm64 = new Target(TargetOs.Linux, TargetArch.Arm64, TargetAbi.Gnu),
			windows = new Target(TargetOs.Windows, TargetArch.X64, TargetAbi.Msvc);
		HostFiles.createDirectory(Paths.join([fakeSdk, "lib", arm64.toString()]));
		function generate(target:Target, compiler:String, development:Bool = false):String
			return AotNinjaBuilder.generate({
				sdk: fakeSdk,
				target: target,
				cSourcesDir: Paths.join([tmpRoot, "gen-c"]),
				buildDir: Paths.join([tmpRoot, "aot-parity"]),
				outputExecutable: Paths.join([tmpRoot, "aot-parity", "demo"]),
				exports: false,
				development: development,
				compilerOverride: compiler
			});
		// Use non-existent GCC path so macOS's `/usr/bin/gcc` (Apple Clang) is not probed as Clang.
		var gcc = generate(arm64, Paths.join([tmpRoot, "fake-gcc"])),
			clang = generate(arm64, "clang"),
			clangCl = generate(windows, "clang-cl");
		expectContains(gcc, NativeCompilerSpec.aotModuleFlags(false, false, TargetArch.Arm64, false).join(" "),
			"GCC arm64 flags");
		expectContains(gcc, "-fno-schedule-fusion", "GCC arm64 keeps fields apart");
		expectContains(clang, NativeCompilerSpec.AOT_GNU_FLAGS.join(" "), "Clang flags");
		expectNotContains(clang, "-fno-crossjumping", "Clang has no GCC flags");
		expectContains(clangCl, NativeCompilerSpec.AOT_CLANG_CL_FLAGS.join(" "), "clang-cl flags");
		// A release keeps line tables only; a development build has the variables and types too. Each compile says so
		// once: these are all the debug flags of every one, in order.
		var linux = new Target(TargetOs.Linux, TargetArch.Arm64, TargetAbi.Gnu);
		for (toolchain in [
			{target: linux, compiler: Paths.join([tmpRoot, "fake-gcc"]), release: "-g1", development: "-g"},
			{target: linux, compiler: "clang", release: "-g1", development: "-g"},
			{target: windows, compiler: "clang-cl", release: "/Z7 -gline-tables-only", development: "/Z7"},
			{target: windows, compiler: "cl", release: "/Z7", development: "/Z7"}
		])
			for (development in [false, true]) {
				var compiles = 0;
				for (line in generate(toolchain.target, toolchain.compiler, development).split("\n")) {
					var text = line.trim();
					if (!text.startsWith("cflags = "))
						continue;
					compiles++;
					var debug = [
						for (flag in text.split(" "))
							if (flag.startsWith("-g") || flag.startsWith("/clang:-g") || flag == "/Z7"
							|| flag == "/Zi") flag
					];
					expectEqual(debug.join(" "), development ? toolchain.development : toolchain.release,
						'${toolchain.compiler} debug flags, development $development');
				}
				expect(compiles > 0, '${toolchain.compiler} compiles');
			}
		// CMake derives its development options from the release ones the same way.
		expectContains(cmake, 'list(TRANSFORM HAXEON_C_MODULE_FULL_DEBUG_OPTIONS REPLACE "^-g1$$" "-g")',
			"CMake development flags");
		expectContains(cmake, "list(REMOVE_ITEM HAXEON_C_MODULE_FULL_DEBUG_OPTIONS -gline-tables-only)",
			"CMake development flags under clang-cl");
	}

	/** Checks the words of each `set(name ...)` and `list(APPEND name ...)` of `cmake` against `expected`. */
	static function expectCMakeValues(cmake:String, name:String, expected:Array<Array<String>>):Void {
		var actual:Array<String> = [],
			statement:Null<String> = null;
		for (line in cmake.split("\n")) {
			var text = line.trim();
			for (opening in ['set($name ', 'list(APPEND $name '])
				if (text.startsWith(opening)) {
					statement = "";
					text = text.removePrefix(opening);
				}
			if (statement == null)
				continue;
			statement += " " + text;
			if (text.endsWith(")")) {
				var words = statement.removeSuffix(")").replace('"-framework CoreServices"', "framework:CoreServices")
					.replace("${CMAKE_DL_LIBS}", "dl");
				actual.push([for (word in words.split(" ")) if (word != "") word].join(" "));
				statement = null;
			}
		}
		expectEqual(actual.join(" | "), [for (values in expected) values.join(" ")].join(" | "),
			'$name in HaxeonTarget.cmake');
	}

	static function testNativeFileOps(tmpRoot:String):Void {
		var opsDir = Paths.join([tmpRoot, "file-ops"]),
			srcFile = Paths.join([opsDir, "src.bin"]),
			dstFile = Paths.join([opsDir, "sub", "dst.bin"]);
		HostFiles.createDirectory(opsDir);
		HostFiles.writeText(srcFile, "hello-v1");
		Files.setExecutable(srcFile).unwrap();
		NativeFileOps.replaceFile(srcFile, dstFile);
		expectEqual(HostFiles.readText(dstFile), "hello-v1", "replaceFile creates destination");
		if (!platform.HostSystem.isWindows())
			expect(Files.metadata(dstFile).unwrap().isExecutable(), "replaceFile preserves executable bit");
		HostFiles.writeText(srcFile, "hello-v2");
		NativeFileOps.replaceFile(srcFile, dstFile);
		expectEqual(HostFiles.readText(dstFile), "hello-v2", "replaceFile updates destination");
		expect(!NativeFileOps.replaceFileIfChanged(srcFile, dstFile), "replaceFileIfChanged skips identical file");
		expectEqual(NinjaWriter.escapePath("C:/a b/$x"), "C$:/a$ b/$$x", "NinjaWriter.escapePath");
		expectEqual(NinjaWriter.formatSysLibs(["m", "pthread", "framework:CoreServices"], false).join(" "),
			"-lm -pthread -framework CoreServices", "NinjaWriter.formatSysLibs POSIX");
		expectEqual(NinjaWriter.formatSysLibs(["ws2_32", "bcrypt.lib"], true).join(" "),
			"ws2_32.lib bcrypt.lib", "NinjaWriter.formatSysLibs MSVC");

		var fromA = Paths.join([opsDir, "fromA"]),
			fromB = Paths.join([opsDir, "fromB"]),
			shipDir = Paths.join([opsDir, "ship"]);
		HostFiles.createDirectory(fromA);
		HostFiles.createDirectory(fromB);
		HostFiles.writeText(Paths.join([fromA, "libone.so"]), "one-v1");
		HostFiles.writeText(Paths.join([fromB, "libtwo.so"]), "two-v1");
		HostFiles.writeText(Paths.join([fromB, "ignored.txt"]), "not-a-lib");

		expect(NativeFileOps.publishLibraries([fromA, fromB], shipDir), "first publish reports changed");
		expect(HostFiles.exists(Paths.join([shipDir, "libone.so"])), "libone.so published");
		expect(HostFiles.exists(Paths.join([shipDir, "libtwo.so"])), "libtwo.so published");
		expect(!HostFiles.exists(Paths.join([shipDir, "ignored.txt"])), "non-library ignored");
		expect(!NativeFileOps.publishLibraries([fromA, fromB], shipDir), "unchanged publish reports false");

		HostFiles.deleteFile(Paths.join([fromB, "libtwo.so"]));
		expect(NativeFileOps.publishLibraries([fromA, fromB], shipDir), "pruning stale lib reports changed");
		expect(!HostFiles.exists(Paths.join([shipDir, "libtwo.so"])), "stale libtwo.so pruned");
		expectEqual(HostFiles.readText(Paths.join([shipDir, ".haxeon-published"])), "libone.so\n",
			"manifest reflects remaining libraries");

		// Test prunePublished: stale directory goes whole; unpublished removes recorded libs & manifest, keeps others.
		var staleDir = Paths.join([opsDir, "stale-pkg"]),
			unpubDir = Paths.join([opsDir, "unpub-pkg"]);
		HostFiles.createDirectory(staleDir);
		HostFiles.writeText(Paths.join([staleDir, "libstale.so"]), "stale");
		HostFiles.writeText(Paths.join([staleDir, ".haxeon-published"]), "libstale.so\n");
		HostFiles.createDirectory(unpubDir);
		HostFiles.writeText(Paths.join([unpubDir, "libold.so"]), "old");
		HostFiles.writeText(Paths.join([unpubDir, "keep-me.txt"]), "keep");
		HostFiles.writeText(Paths.join([unpubDir, ".haxeon-published"]), "libold.so\n");
		expect(NativeFileOps.prunePublished([staleDir], [unpubDir]), "prunePublished reports changed");
		expect(!HostFiles.exists(staleDir), "stale package directory removed");
		expect(HostFiles.exists(unpubDir), "unpublished directory kept");
		expect(!HostFiles.exists(Paths.join([unpubDir, "libold.so"])), "unpublished library removed");
		expect(!HostFiles.exists(Paths.join([unpubDir, ".haxeon-published"])), "unpublished manifest removed");
		expect(HostFiles.exists(Paths.join([unpubDir, "keep-me.txt"])), "non-published file preserved");

		// Verify CMakeToolchain pinned metadata and asset hash length.
		var cmakeAsset = CMakeToolchain.releaseAsset();
		expectEqual(cmakeAsset.sha256.byteLength(), 64, "CMakeToolchain pinned SHA-256 length");
		expectContains(CMakeToolchain.pinnedExecutable(tmpRoot), "cmake", "CMakeToolchain pinnedExecutable path");
	}

	static function makeEnv(tmpRoot:String, target:Target, profile:BuildProfile):BuildEnvironment {
		var isWin = target.os == TargetOs.Windows,
			isMsvc = isWin && target.abi == TargetAbi.Msvc,
			isMac = target.os == TargetOs.MacOS,
			tc = new ToolchainInfo(isMsvc ? "cl" : (isMac ? "clang" : "cc"),
				isMsvc ? "cl" : (isMac ? "clang++" : "c++"), isMsvc ? "lib" : "ar", isMsvc ? ".obj" : ".o",
				isMsvc ? ".lib" : ".a", isWin ? ".dll" : (isMac ? ".dylib" : ".so"), null, null, null, [], [], isMac);
		return new BuildEnvironment(tmpRoot, Paths.join([tmpRoot, "build"]), profile, target, tc);
	}

	static function makeSyntheticArchive(names:Array<String>, is64:Bool):Bytes {
		var entrySize = is64 ? 8 : 4,
			payload = new BytesBuffer();
		if (is64) {
			writeUInt32Be(payload, 0);
			writeUInt32Be(payload, names.length);
		} else {
			writeUInt32Be(payload, names.length);
		}
		for (_ in 0...names.length) {
			if (is64)
				writeUInt32Be(payload, 0);
			writeUInt32Be(payload, 0);
		}
		for (name in names) {
			payload.addString(name);
			payload.addByte(0);
		}
		var body = payload.getBytes(),
			header = new BytesBuffer();
		header.addString("!<arch>\n");
		var memberName = is64 ? "/SYM64/         " : "/               ";
		header.addString(memberName); // 16 bytes
		header.addString("0           "); // mtime 12
		header.addString("0     "); // uid 6
		header.addString("0     "); // gid 6
		header.addString("0       "); // mode 8
		var sizeStr = '${body.length}';
		while (sizeStr.byteLength() < 10)
			sizeStr += " ";
		header.addString(sizeStr); // size 10
		header.addString("`\n"); // magic 2
		header.addBytes(body, 0, body.length);
		return header.getBytes();
	}

	static function writeUInt32Be(buf:BytesBuffer, value:Int):Void {
		buf.addByte((value >>> 24) & 0xFF);
		buf.addByte((value >>> 16) & 0xFF);
		buf.addByte((value >>> 8) & 0xFF);
		buf.addByte(value & 0xFF);
	}

	static function removeTree(path:String):Void {
		if (HostFiles.exists(path))
			_ = Files.removeTree(path);
	}
}
