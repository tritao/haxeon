package compiler.ffi;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.ffi.hxi.HxiAbi;
import compiler.ffi.hxi.HxiInterfaceOrder;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiProjectedModule;
import compiler.ffi.hxi.HxiProjection;
import compiler.ffi.hxi.HxiProjectionProfile;
import compiler.ffi.hxi.HxiValidator;
import compiler.ir.Ir.IrCNative;

typedef FfiInterfaceSource = {
	final path:String;
	final text:String;
}

typedef FfiProjectionSource = {
	final path:String;
	final text:String;
}

/** Immutable source snapshot used when rebuilding a compiler candidate. */
class FfiConfiguration {
	final interfaces:Array<FfiInterfaceSource>;
	final projections:Array<FfiProjectionSource>;

	public function new(?interfaces:Array<FfiInterfaceSource>, ?projections:Array<FfiProjectionSource>) {
		this.interfaces = interfaces == null
			? [] : HxiInterfaceOrder.dependenciesFirst([for (source in interfaces)
			{
				path: source.path,
				text: source.text
			}]);
		this.projections = projections == null ? [] : [for (source in projections) {
			path: source.path, text: source.text
		}];
	}

	public function interfaceSources():Array<FfiInterfaceSource>
		return [for (source in interfaces) {
			path: source.path, text: source.text
		}];

	public function projectionSources():Array<FfiProjectionSource>
		return [for (source in projections) {
			path: source.path, text: source.text
		}];
}

/** A native type as a registered interface projects it into Haxe (`FfiRegistry.projectedType`). */
typedef FfiProjectedType = {
	final interfaceName:String;
	final module:String;
	final name:String;
}

/** The declarations an interface takes from the interfaces it depends on. */
typedef FfiComposition = {
	final omitted:Map<String, Bool>;
	final declarations:Map<String, HxiDeclaration>;
}

/**
 * The FFI interfaces (HXI) and Haxe projection profiles a compiler was given, with what is derived from them: compositions, ABIs,
 * the projected Haxe modules and where their declarations come from. Each projected module is handed to `projected`, which the
 * compiler turns into a source update; a projection with no source is handed over with empty text.
 */
class FfiRegistry {
	final interfaceSources:Array<FfiInterfaceSource> = [];
	final interfaceModels:Map<String, HxiInterface> = [];
	final projectionSources:Array<FfiProjectionSource> = [];
	final projectionProfiles:Map<String, HxiProjectionProfile> = [];
	final projectionPaths:Map<String, String> = [];
	final projectionCache:Map<String, Array<HxiProjectedModule>> = [];
	final sourceOrigins:Map<String, Map<String, SourceSpan>> = [];
	final compositionCache:Map<String, FfiComposition> = [];
	final abiCache:Map<String, HxiAbi> = [];
	final projected:(path:String, source:String) -> Void;
	final removed:Null<(path:String) -> Void>;

	/** The profile portable interfaces are laid out for (`HxiInterface.resolve`). */
	var portableProfile = "portable-abi64";

	var hasPortableInterface = false;

	/** The C natives of the registered interfaces, made when first asked for after a registration. */
	var natives:Null<Array<IrCNative>> = null;

	public function new(@:escaping projected:(path:String, source:String) -> Void,
			@:escaping ?removed:(path:String) -> Void) {
		this.projected = projected;
		this.removed = removed;
	}

	/** The sources registered so far, for another compiler of the same program. */
	public function configuration():FfiConfiguration
		return new FfiConfiguration(interfaceSources, projectionSources);

	/** Lay out portable interfaces for `profile`; the ones already registered keep theirs, so it cannot change after them. */
	public function usePortableProfile(profile:String):Void {
		if (profile == portableProfile)
			return;
		if (hasPortableInterface)
			throw new InternalError('Portable FFI interfaces are laid out for "$portableProfile", not "$profile"');
		portableProfile = profile;
		natives = null;
	}

	/**
	 * Parse, validate and register one ABI interface, projecting it when its profile is already registered. `given` is what
	 * `HxiParser.parse` made of this path and source, for a caller that has parsed it.
	 */
	public function registerInterface(path:String, source:String, ?given:HxiInterface):Void {
		var parsed = given ?? HxiParser.parse(path, source);
		if (parsed.target == HxiInterface.PORTABLE)
			hasPortableInterface = true;
		var model = parsed.resolve(portableProfile);
		if (interfaceModels.exists(model.name))
			throw new InternalError('FFI interface "${model.name}" is already registered');
		var dependencies:Array<HxiInterface> = [];
		for (dependencyName in model.dependencies) {
			var dependency = interfaceModels.get(dependencyName);
			if (dependency != null)
				dependencies.push(dependency);
		}
		HxiValidator.validateComposition(model, dependencies);
		var composition = buildComposition(model),
			profile = projectionProfiles.get(model.name);
		if (profile != null) {
			var profilePath = projectionPaths.get(model.name);
			if (profilePath == null)
				throw new InternalError('FFI projection path missing for interface "${model.name}"');
			HxiProjection.validateProfile(profilePath, model, composition.omitted, composition.declarations, profile);
		}
		interfaceModels.set(model.name, model);
		interfaceSources.push({path: path, text: source});
		compositionCache.set(model.name, composition);
		refreshProjection(model);
		natives = null;
	}

	/** Register the Haxe-only naming policy of one interface, projecting it again when the interface is registered. */
	public function registerProjection(path:String, source:String):Void {
		var profile = HxiProjectionProfile.parse(path, source),
			name = profile.interfaceName;
		if (name == null)
			throw new InternalError('FFI projection "$path" does not name an interface');
		if (projectionProfiles.exists(name))
			throw new InternalError('FFI projection for interface "$name" is already registered');
		var model = interfaceModels.get(name);
		if (model != null) {
			var composition = compositionOf(model);
			HxiProjection.validateProfile(path, model, composition.omitted, composition.declarations, profile);
		}
		projectionProfiles.set(name, profile);
		projectionPaths.set(name, path);
		projectionSources.push({path: path, text: source});
		natives = null;
		if (model != null) {
			var previous = projectionCache.get(name);
			projectionCache.remove(name);
			refreshProjection(model, previous);
		}
	}

	/** The files, as their modules see them, of the Haxe modules the interface `name` is projected into; none when it is not registered. */
	public function projectedFiles(name:String):Array<String>
		return [
			for (projection in projectionCache.get(name) ?? [])
				if (!projection.source.isEmpty()) projection.path + ".hx"
		];

	/** Validated ABI interfaces in deterministic interface-name order. */
	public function interfaces():Array<HxiInterface> {
		var names = [for (name in interfaceModels.keys()) name];
		std.Comparison.sort(names);
		var result:Array<HxiInterface> = [];
		for (name in names) {
			var model = interfaceModels.get(name);
			if (model != null)
				result.push(model);
		}
		return result;
	}

	/** The C natives of every interface, in interface-name order. */
	public function cNatives():Array<IrCNative> {
		var known = natives;
		if (known == null) {
			for (name in sortedProjectionNames())
				if (!interfaceModels.exists(name))
					throw new InternalError('FFI projection "${projectionPaths.get(name)}" names unknown interface "$name"');
			known = [];
			for (model in interfaces()) {
				var composition = compositionOf(model);
				for (native in HxiProjection.cNatives(model, composition.omitted, composition.declarations,
					abiOf(model, composition),
					projectionProfiles.get(model.name)))
					known.push(native);
			}
			natives = known;
		}
		return known.copy();
	}

	/**
	 * The Haxe declaration a registered interface projects the native type `nativeName` as (a C record, enumeration, handle or
	 * callback): its interface, the module it is declared in and its Haxe name, or null when no interface declares it. Only
	 * a diagnostic asks, so the projection is planned again rather than kept.
	 */
	public function projectedType(nativeName:String):Null<FfiProjectedType> {
		for (model in interfaces()) {
			var composition = compositionOf(model);
			if (composition.omitted.exists(nativeName))
				continue;
			var projections = projectionCache.get(model.name);
			if (projections == null || projections.length == 0)
				continue;
			var plan = HxiProjection.plan(model.name + ".hxmap", model, composition.omitted, composition.declarations,
				abiOf(model, composition), projectionProfiles.get(model.name)),
				name:Null<String> = null;
			for (structure in plan.structures)
				if (structure.nativeName == nativeName)
					name = structure.name;
			for (enumeration in plan.enums)
				if (enumeration.nativeName == nativeName)
					name = enumeration.name;
			for (handle in plan.handles)
				if (handle.nativeName == nativeName)
					name = handle.name;
			for (callback in plan.callbacks)
				if (callback.nativeName == nativeName)
					name = callback.name;
			if (name != null)
				for (projection in projections)
					if (!projection.source.isEmpty() && projection.origins.exists(name))
						return {interfaceName: model.name, module: projection.path, name: name};
		}
		return null;
	}

	/** Resolve generated declarations and their helper members to the owning ABI source. */
	public function sourceOrigin(path:String, name:String):Null<SourceSpan> {
		var origins = sourceOrigins.get(path);
		if (origins == null)
			return null;
		var candidate = name;
		while (!candidate.isEmpty()) {
			var origin = origins.get(candidate);
			if (origin != null)
				return origin;
			var qualified = candidate.splitOnce(".");
			if (qualified == null)
				break;
			candidate = qualified.after;
		}
		// Synthesized methods such as SurfaceHandle.invalid() belong to their type.
		var member = name.findLast(".");
		return member == null ? null : sourceOrigin(path, name.slice(name.startIndex(), member));
	}

	function refreshProjection(model:HxiInterface, ?previous:Array<HxiProjectedModule>):Void {
		var projections = projectionCache.get(model.name);
		if (projections == null) {
			var composition = compositionOf(model);
			projections = HxiProjection.modules(model, composition.omitted, composition.declarations,
				abiOf(model, composition),
				projectionProfiles.get(model.name));
			projectionCache.set(model.name, projections);
		}
		if (previous != null) {
			var currentPaths:Map<String, Bool> = [
				for (projection in projections)
					if (!projection.source.isEmpty()) projection.path + ".hx" => true
			];
			for (old in previous) {
				var oldPath = old.path + ".hx";
				if (!currentPaths.exists(oldPath)) {
					sourceOrigins.remove(oldPath);
					var onRemoved = removed;
					if (onRemoved != null)
						onRemoved(oldPath);
				}
			}
		}
		for (projection in projections) {
			if (!projection.source.isEmpty())
				sourceOrigins.set(projection.path + ".hx", projection.origins);
			projected(projection.path + ".hx", projection.source);
		}
	}

	function abiOf(model:HxiInterface, composition:FfiComposition):HxiAbi {
		var abi = abiCache.get(model.name);
		if (abi == null) {
			abi = HxiAbi.forInterface(model, composition.declarations);
			abiCache.set(model.name, abi);
		}
		return abi;
	}

	function compositionOf(model:HxiInterface):FfiComposition {
		var cached = compositionCache.get(model.name);
		if (cached != null)
			return cached;
		var result = buildComposition(model);
		compositionCache.set(model.name, result);
		return result;
	}

	function buildComposition(model:HxiInterface):FfiComposition {
		// Imported HXI files can repeat declarations from included headers. Keep
		// those snapshots available for ABI classification, but emit each shared
		// declaration and native symbol from its owning interface only.
		var omitted:Map<String, Bool> = [],
			declarations:Map<String, HxiDeclaration> = [],
			visited:Map<String, Bool> = [],
			active:Map<String, Bool> = [];
		for (dependency in model.dependencies)
			collectDependency(model.name, dependency, omitted, declarations, visited, active);
		return {omitted: omitted, declarations: declarations};
	}

	function sortedProjectionNames():Array<String> {
		var names = [for (name in projectionProfiles.keys()) name];
		std.Comparison.sort(names);
		return names;
	}

	function collectDependency(owner:String, name:String, omitted:Map<String, Bool>,
			declarations:Map<String, HxiDeclaration>, visited:Map<String, Bool>,
			active:Map<String, Bool>):Void {
		if (active.get(name) == true)
			throw new InternalError('Cyclic HXI dependency involving "$owner" and "$name"');
		if (visited.get(name) == true)
			return;
		var dependency = interfaceModels.get(name);
		if (dependency == null)
			throw new InternalError('FFI interface "$owner" depends on unknown interface "$name"');
		active.set(name, true);
		for (nested in dependency.dependencies)
			collectDependency(owner, nested, omitted, declarations, visited, active);
		active.remove(name);
		visited.set(name, true);
		for (declaration in dependency.declarations) {
			var declarationName = declarationNameOf(declaration);
			omitted.set(declarationName, true);
			if (!declarations.exists(declarationName))
				declarations.set(declarationName, declaration);
		}
	}

	static function declarationNameOf(declaration:HxiDeclaration):String
		return switch declaration {
			case Opaque(name, _) | Alias(name, _, _) | Handle(name, _, _, _) | Constant(name, _, _) | Structure(name,
				_, _) | Enumeration(name, _, _, _, _) | Callback(name, _, _, _, _) | Function(name, _, _, _, _, _, _,
				_): name;
		};
}
