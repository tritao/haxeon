package cli.ffi;

import compiler.backend.hl.lower.HlLoweringDecisions;
import compiler.core.InternalError;
import compiler.driver.ResponseFile;
import compiler.ffi.FfiRegistry;
import compiler.ffi.hxi.HxiParser;
import compiler.ir.Ir.IrCNative;
import platform.HostFiles;
import std.process.Environment;

/**
 * `haxeon ffi project`: prints the Haxe a compiler generates for HXI interfaces, through the registry a compile uses, so what
 * it prints is what a build compiles. With `--calls` it prints instead how each C function is called: its arguments' types
 * and modes, and whether HashLink calls it directly or through the runtime's dispatch (ADR 0017).
 */
class ProjectMain {
	static function main():Void
		Environment.exit(run(Environment.arguments()));

	public static function run(arguments:Array<String>):Int {
		var interfaces:Array<String> = [],
			projections:Array<String> = [],
			profile = "portable-abi64",
			module:Null<String> = null,
			calls = false;
		for (argument in ResponseFile.expand(arguments))
			if (argument.startsWith("--profile="))
				profile = argument.removePrefix("--profile=");
			else if (argument.startsWith("--projection="))
				projections.push(argument.removePrefix("--projection="));
			else if (argument.startsWith("--module=")) // A dotted module name, as `nativekit.ffi.NativeKit`.
				module = argument.removePrefix("--module=");
			else if (argument == "--calls")
				calls = true;
			else if (argument.startsWith("--"))
				throw new InternalError('Unknown FFI project option "$argument"');
			else
				interfaces.push(argument);
		if (interfaces.length == 0)
			throw new InternalError(cli.CliHelp.FFI_PROJECT_USAGE);

		var modules:Array<String> = [], sources:Map<String, String> = [];
		var registry = new FfiRegistry((path, source) -> {
			if (!sources.exists(path))
				modules.push(path);
			sources.set(path, source);
		});
		registry.usePortableProfile(profile);
		for (path in projections)
			registry.registerProjection(path, HostFiles.readText(path));
		registerInDependencyOrder(registry, interfaces, profile);

		if (calls) {
			for (native in registry.cNatives())
				println(describeCall(native));
			return 0;
		}
		var printed = 0;
		for (path in modules) {
			var source = sources.get(path);
			if (source == "" || (module != null && path != module + ".hx"))
				continue;
			println('// $path');
			println(source);
			printed++;
		}
		if (module != null && printed == 0)
			throw new InternalError('No projected module "$module"; the interfaces project ${[for (path in modules) if (sources.get(path) != "") path.removeSuffix(".hx")].join(", ")}');
		return 0;
	}

	/** Registers each interface after the ones it depends on, as a build's own order may differ from the command line's. */
	static function registerInDependencyOrder(registry:FfiRegistry, paths:Array<String>, profile:String):Void {
		var pending = [for (path in paths) {path: path, text: HostFiles.readText(path)}];
		var registered:Map<String, Bool> = [];
		while (pending.length > 0) {
			var progressed = false;
			for (entry in pending.copy()) {
				var model = HxiParser.parse(entry.path, entry.text).resolve(profile);
				var ready = true;
				for (dependency in model.dependencies)
					if (!registered.exists(dependency))
						ready = false;
				if (!ready)
					continue;
				registry.registerInterface(entry.path, entry.text);
				registered.set(model.name, true);
				pending.remove(entry);
				progressed = true;
			}
			if (!progressed)
				throw new InternalError('FFI interfaces ${[for (entry in pending) entry.path].join(", ")} depend on interfaces not given; give their files too');
		}
	}

	static function describeCall(native:IrCNative):String {
		var direct = HlLoweringDecisions.directCNative(native) != null;
		var parts = [
			for (index in 0...native.arguments.length)
				'${native.arguments[index]} ${native.argumentModes[index]}'
		];
		var result = '${native.result}';
		if (native.pointerOwnership != "unspecified" || native.pointerRelease != null)
			result +=
				' owned:${native.pointerOwnership}${native.pointerRelease == null ? "" : "/" + native.pointerRelease}';
		if (native.pointerLength != null)
			result += ' length:${native.pointerLength}';
		if (native.fixedResult != null)
			result += ' record:${native.fixedResult.size}';
		return '${direct ? "direct  " : "dispatch"} ${native.name}(${parts.join(", ")}) -> $result [${native.signature}]';
	}
}
