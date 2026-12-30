package editor.lsp;

import compiler.SourcePackages.SourcePackage;
import compiler.backend.BackendTargets;
import compiler.backend.MemoryContract;
import compiler.backend.MemoryContract.MemoryContractCodec;
import compiler.core.DiskFiles;
import compiler.core.DynamicJson;
import compiler.core.InternalError;
import compiler.ffi.FfiRegistry.FfiConfiguration;
import compiler.ffi.hxi.HxiInterfaceOrder;
import runtime.DynamicAccess;
import workspace.ProjectWorkspace.HaxeProjectConfiguration;

/**
 * The UI packages unpacked in the browser (`site/scripts/pack-ui-sdk.mjs`): what `haxeon build` reads from their manifests
 * and the web host, from the archive's `config.json`.
 */
class UiSdk {
	public final packages:Array<SourcePackage>;
	public final interfaces:Array<{path:String, text:String}>;
	public final projections:Array<{path:String, text:String}>;
	public final memoryContract:MemoryContract;

	function new(packages:Array<SourcePackage>, interfaces:Array<{path:String, text:String}>,
			projections:Array<{path:String, text:String}>, memoryContract:MemoryContract) {
		this.packages = packages;
		this.interfaces = interfaces;
		this.projections = projections;
		this.memoryContract = memoryContract;
	}

	public static function load(configPath:String):UiSdk {
		var config:Dynamic = DynamicJson.parse(DiskFiles.readText(configPath));
		var entries = cast(field(config, "packages"), Array<Dynamic>);
		var packages = [
			for (entry in entries)
				new SourcePackage(text(entry, "name"), text(entry, "root"), strings(entry, "friends"))
		];
		return new UiSdk(packages, sources(strings(config, "interfaces")), sources(strings(config, "projections")),
			MemoryContractCodec.load(text(config, "memoryContract")));
	}

	static function field(object:Dynamic, name:String):Dynamic {
		var value:Dynamic = DynamicAccess.field(object, name);
		if (value == null)
			throw new InternalError('The UI SDK configuration has no "$name"');
		return value;
	}

	static function text(object:Dynamic, name:String):String
		return cast(field(object, name), String);

	static function strings(object:Dynamic, name:String):Array<String> {
		return [for (value in cast(field(object, name), Array<Dynamic>)) cast(value, String)];
	}

	static function sources(paths:Array<String>):Array<{path:String, text:String}>
		return [for (path in paths) {path: path, text: DiskFiles.readText(path)}];

	/**
	 * The language server's configuration of a playground program over these packages: as a project's, with the packages'
	 * bindings only, not the Wasm runtime's, which a build adds.
	 */
	public function configuration():HaxeProjectConfiguration {
		var classPaths = ["/workspace/src"].concat([for (entry in packages) entry.root]);
		return new HaxeProjectConfiguration("/ui-sdk/config.json", classPaths, ["Main"],
			BackendTargets.defines("wasm32"), [],
			new FfiConfiguration(HxiInterfaceOrder.dependenciesFirst(interfaces), projections), null, packages, null,
			null,
			["/workspace/src"], null, null, false, ["/workspace/src"]);
	}
}
