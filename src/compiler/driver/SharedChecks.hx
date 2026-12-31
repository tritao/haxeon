package compiler.driver;

import compiler.core.DiskFiles;
import compiler.core.Paths;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.SourcePackages;
import compiler.backend.BackendTargets;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.doc.DocumentationCoverage;
import compiler.compilation.SourceManifestLoader.SourcePlace;
import compiler.compilation.SourceManifestLoader.SourcePlacer;
import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiProjectionProfile;
import compiler.modules.ModulePath;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;
import compiler.modules.SharedHelperModule;

/** An FFI interface of a request, with the projection it is given. */
private typedef SharedInterface = {
	final path:String;

	/** The interface's text and its projection's: requests that name the interface share it when these are equal. */
	final identity:String;

	final projectionPath:Null<String>;
}

/** What a request brings to a group: its sources and FFI interfaces, by the names a program knows them by. */
private class SharedMember {
	public final request:CompilerRequest;

	/** Each source file's place, by its module. */
	public final places:Map<String, SourcePlace> = [];

	/** Each source file as the request names it, by its module. */
	public final files:Map<String, String> = [];

	public final interfaces:Map<String, SharedInterface> = [];

	/** The request's own file, by the file of the same text the group reads in its place. */
	public final relocated:Map<String, String> = [];

	public function new(request:CompilerRequest)
		this.request = request;
}

/**
 * Requests one compiler answers. It types the program of everything they describe, once, and each request's own program is the
 * part of that one its modules reach (`Compiler.programOf`).
 */
private class SharedGroup {
	public final members:Array<SharedMember> = [];

	/** The members `answer` has not taken yet: with none left, the compiler goes. */
	var remaining:Int = 0;

	/** Each module's file, by its canonical path, and that path as a request names it. */
	final physical:Map<String, String> = [];

	final texts:SharedTexts;
	final reported:SharedWarnings;

	/** Told how the group went about its answers, for the requests that ask for details. */
	final note:(String) -> Void;

	/** The members the compiler types together: all of them, but for those that see a module that does not type. */
	var typed:Array<SharedMember> = [];

	var settled = false;
	var session:Null<CompilerSession> = null;
	var compiler:Null<Compiler> = null;
	var shared:Null<SharedOptions> = null;
	var implied:Array<String> = [];
	var interfaces:Map<String, SharedInterface> = [];

	/** How many times the group leaves out the members that see an error and types the others, before it leaves them all out. */
	static inline final ATTEMPTS = 6;

	public function new(texts:SharedTexts, reported:SharedWarnings, @:escaping note:(String) -> Void) {
		this.texts = texts;
		this.note = note;
		this.reported = reported;
	}

	/** Takes `member` in, unless it gives a module, an FFI interface or a package another meaning than a member here does. */
	public function accept(member:SharedMember):Bool {
		for (module => place in member.places) {
			var known = physical.get(module);
			if (known != null && known != place.physical
				&& texts.read(known) != texts.read(place.physical))
				return false;
		}
		for (name => shared in member.interfaces) {
			var known = interfaces.get(name);
			if (known != null && known.identity != shared.identity)
				return false;
		}
		for (other in members)
			if (!SharedOptions.samePackages(other.request.options, member.request.options))
				return false;
		for (module => place in member.places) {
			var known = physical.get(module);
			if (known == null)
				physical.set(module, place.physical);
		}
		for (name => shared in member.interfaces)
			if (!interfaces.exists(name))
				interfaces.set(name, shared);
		members.push(member);
		remaining++;
		return true;
	}

	/**
	 * Answers `member` with the group's compiler: writes its API model and returns the warnings of its program that no member had
	 * before, as its request prints them. Null when the answer is not certainly the one a compiler of its own would give, which
	 * then must give it: the request's sources do not type, or its program took in something the request does not name.
	 */
	public function answer(member:SharedMember):Null<String> {
		remaining--;
		if (!settled) {
			settled = true;
			settle();
		}
		var active = compiler,
			result = (active == null
				|| typed.indexOf(member) < 0) ? null : try describe(member, active) catch (error:Exception) {
					note('${member.request.apiJsonOutput}: ${error.message}');
					null;
				};
		if (remaining == 0)
			release();
		return result;
	}

	function release():Void {
		var held = session;
		if (held != null)
			held.reset();
		session = null;
		compiler = null;
	}

	/** Types what the members describe, leaving out those that see a module with an error until the others type. */
	function settle():Void {
		typed = members.copy();
		for (_ in 0...ATTEMPTS) {
			if (typed.length < 2)
				break;
			var made = new CompilerSession(), active:Null<Compiler> = null;
			session = made;
			try {
				var prepared = made.prepare(merged(), _ -> {}), roots:Map<String, Bool> = [];
				active = prepared;
				for (member in typed)
					for (name in described(member, prepared))
						roots.set(name, true);
				var result = prepared.analyze(ModuleReachability.NO_ENTRY, null, {
					requireEntry: false,
					roots: sorted(roots),
					indexSemantics: false
				});
				implied = result.impliedModules ?? [];
				note('typed ${result.moduleNames.length} modules for ${typed.length} descriptions together');
				compiler = prepared;
				return;
			} catch (error:CompileError) {
				var broken = active == null ? null : modulesOf(error, active);
				release();
				note('descriptions do not type together: ${error.diagnostics[0].format()}');
				if (broken == null)
					break;
				var sound = [for (member in typed) if (!seesAny(member, broken)) member];
				if (sound.length == typed.length)
					break;
				typed = sound;
			} catch (error:Exception) {
				note("descriptions do not type together: " + error.message);
				release();
				break;
			}
		}
		typed = [];
	}

	/** The modules the diagnostics of `error` are in, or null when one is in none. */
	static function modulesOf(error:CompileError, compiler:Compiler):Null<Array<String>> {
		var byPath:Map<String, String> = [for (name => state in compiler.modules) state.source.path => name],
			names:Array<String> = [];
		for (diagnostic in error.diagnostics) {
			var name = byPath.get(diagnostic.span.file.path);
			if (name == null)
				return null;
			names.push(name);
		}
		return names;
	}

	static function seesAny(member:SharedMember, modules:Array<String>):Bool {
		for (name in modules)
			if (member.places.exists(name))
				return true;
		return false;
	}

	function describe(member:SharedMember, active:Compiler):Null<String> {
		var request = member.request,
			roots = described(member, active),
			program = active.programOf(roots, implied);
		var options = shared;
		if (options == null || !sameProgram(member, active, options, program))
			return null;
		// A program with `@:noGc` functions of its own is audited alone, as its own check audits it.
		if (active.noGcCheck.declared(program))
			return null;
		var warnings:Array<Diagnostic> = [];
		for (name in program) {
			var state = active.modules.get(name);
			if (state == null)
				return null;
			for (diagnostic in state.diagnostics)
				if (diagnostic.severity.match(Warning)) {
					var suppressions = state.warningSuppressions;
					if (suppressions != null && suppressions.suppresses(diagnostic.code, diagnostic.span.start))
						continue;
					var leveled = Compiler.warningAtLevel(request.options.warnings, name, diagnostic);
					if (leveled == null)
						continue;
					// A warning that fails the request is its own compiler's to report, which types fewer bodies of a dependency.
					if (request.options.warningsAsErrors || !leveled.severity.match(Warning))
						return null;
					warnings.push(leveled);
				}
		}
		var model = CompilerDriver.describeAnalysis(request, active, roots, member.relocated,
			[for (name in program) name => true]);
		if (request.options.requireDocumentation && DocumentationCoverage.missing(model).length > 0)
			return null;
		CompilerDriver.writeApiModel(request, model);
		var fresh = [for (warning in warnings) if (reported.add(warning)) warning], held = session;
		return (fresh.length == 0
			|| held == null) ? "" : new DiagnosticPrinter(request, held.sourcePlaces).warnings(fresh);
	}

	/** One request with the sources, FFI interfaces and settings of all the members typed together (`typed`). */
	function merged():CompilerRequest {
		var first = typed[0].request,
			roots:Map<String, Bool> = [],
			packageRoots:Map<String, Bool> = [],
			dependencyRoots:Map<String, Bool> = [],
			ownRoots:Map<String, Bool> = [],
			chosen:Map<String, String> = [],
			sources:Array<String> = [],
			standIns:Map<String, Bool> = [];
		interfaces = [];
		for (member in typed) {
			var request = member.request;
			member.relocated.clear();
			for (module => place in member.places) {
				var known = chosen.get(module);
				if (known == null) {
					chosen.set(module, place.physical);
					sources.push(member.files.get(module) ?? place.physical);
				} else if (known != place.physical) {
					member.relocated.set(known, place.physical);
					standIns.set(Paths.directory(known), true);
				}
			}
			for (name => shared in member.interfaces)
				if (!interfaces.exists(name))
					interfaces.set(name, shared);
			for (root in request.roots) {
				roots.set(root, true);
				if (request.dependencyRoots.indexOf(root) < 0)
					ownRoots.set(root, true);
			}
			for (root in request.packageRoots)
				packageRoots.set(root.packageName + "=" + root.path, true);
			for (root in request.dependencyRoots)
				dependencyRoots.set(root, true);
		}
		var options = SharedOptions.merge([for (member in typed) member.request.options], sorted(standIns)),
			arguments = [
				"--target=" + first.target,
				"--build-mode=" + first.buildMode,
				"--stdlib=" + first.stdlib,
				"--no-output",
				"--verbosity=quiet",
				CompileOptions.NO_KEEP_SESSION
			].concat(options.options.arguments().filter(argument -> argument != CompileOptions.REQUIRE_DOCS));
		shared = options;
		for (define in first.defines)
			arguments.push("--define=" + define);
		for (root in sorted(roots))
			arguments.push("--root=" + root);
		for (root in sorted(packageRoots))
			arguments.push("--package-root=" + root);
		for (root in sorted(dependencyRoots))
			if (!ownRoots.exists(root))
				arguments.push("--dependency-root=" + root);
		var names = [for (name in interfaces.keys()) name];
		std.Comparison.sort(names);
		for (name in names) {
			var shared = interfaces.get(name);
			if (shared == null)
				continue;
			arguments.push("--ffi-interface=" + shared.path);
			var projection = shared.projectionPath;
			if (projection != null)
				arguments.push("--ffi-projection=" + projection);
		}
		std.Comparison.sort(sources);
		return CompilerArguments.parse(arguments.concat(sources));
	}

	static function sorted(set:Map<String, Bool>):Array<String> {
		var names = [for (name in set.keys()) name];
		std.Comparison.sort(names);
		return names;
	}

	/** The modules `member` names itself: its sources, and those its FFI interfaces are projected into. */
	static function namedModules(member:SharedMember, compiler:Compiler):Map<String, Bool> {
		var visible:Map<String, Bool> = [for (module in member.places.keys()) module => true];
		for (name in member.interfaces.keys())
			for (file in compiler.ffi.projectedFiles(name))
				visible.set(ModulePath.fromFile(file), true);
		return visible;
	}

	/** The modules `member` describes (`CompilerDriver.describedIn`), each by the file the member itself names it by. */
	static function described(member:SharedMember, compiler:Compiler):Array<String> {
		var directories = CompilerDriver.sourceDirectories(member.request.apiSources), result:Array<String> = [];
		for (name in namedModules(member, compiler).keys()) {
			var state = compiler.modules.get(name);
			if (state != null && CompilerDriver.describedIn(state, directories, ownFile(member, state)))
				result.push(name);
		}
		std.Comparison.sort(result);
		return result;
	}

	static function ownFile(member:SharedMember, state:ModuleState):String {
		var file = state.source.physicalPath;
		return member.relocated.get(file) ?? file;
	}

	/**
	 * Whether `modules`, the program of `member` as the group's compiler has it, is the member's own: each module is the standard
	 * library's or one the member names, from the file it names, and the settings its rules give it are those of the group.
	 */
	function sameProgram(member:SharedMember, compiler:Compiler, shared:SharedOptions, modules:Array<String>):Bool {
		var own = member.request.options,
			visible = namedModules(member, compiler),
			ownPackages = new SourcePackages(own.sourcePackages);
		function differs(name:String, how:String):Bool {
			note('module $name $how for ${member.request.apiJsonOutput}');
			return false;
		}
		for (name in modules) {
			// The helpers of types no declaration owns are every program's.
			if (name == SharedHelperModule.NAME)
				continue;
			var state = compiler.modules.get(name);
			if (state == null)
				return differs(name, "is missing");
			var source = state.source,
				standard = source.isStandardLibrarySource,
				place = member.places.get(name),
				file = ownFile(member, state);
			if ((!standard && !visible.exists(name))
				|| (place != null && (standard || place.path != source.path || place.physical != file)))
				return differs(name, "is another's");
			if (!shared.agree(own, ownPackages, name, file, source.physicalPath, standard))
				return differs(name, "has other settings");
		}
		return true;
	}
}

/** The warnings the batch reported: a dependency's come up again with each package that reaches it. */
private class SharedWarnings {
	final seen:Map<String, Bool> = [];

	public function new() {}

	/** Whether `warning` is new. */
	public function add(warning:Diagnostic):Bool {
		var key = warning.span.file.physicalPath + ":" + warning.span.start + ":" + warning.format();
		if (seen.exists(key))
			return false;
		seen.set(key, true);
		return true;
	}
}

/** The text of each file the requests name, read once while they are grouped. */
private class SharedTexts {
	final texts:Map<String, String> = [];

	public function new() {}

	public function read(path:String):String {
		var known = texts.get(path);
		if (known == null)
			texts.set(path, known = DiskFiles.readText(path));
		return known;
	}

	public function clear():Void
		texts.clear();
}

/**
 * Answers a batch of requests for API descriptions (`--no-output --api-json=`) with as few compilers as their sources allow
 * (`CompilerMain.SHARED_BATCH`): packages of one workspace reach much the same modules, which a compiler of its own for each
 * would parse and type again. What a request gets is what its own compiler would give it: a request the shared one cannot
 * answer so (`SharedGroup.answer`) is left to the caller.
 */
class SharedChecks {
	final members:Array<Null<SharedMember>> = [];
	final groups:Array<Null<SharedGroup>> = [];

	/** Groups `requests`; null stands for one that is no request, and gets no answer. `note` is told how it goes. */
	public function new(requests:Array<Null<CompilerRequest>>, @:escaping note:(String) -> Void) {
		var texts = new SharedTexts(), reported = new SharedWarnings(), byProfile:Map<String, Array<SharedGroup>> = [];
		for (request in requests) {
			var member = request == null || !shareable(request) ? null : try read(request,
				texts) catch (_:Exception) null,
				taken:Null<SharedGroup> = null;
			if (member != null) {
				var key = profile(member.request), known = byProfile.get(key);
				if (known == null)
					byProfile.set(key, known = []);
				for (group in known)
					if (taken == null && group.accept(member))
						taken = group;
				if (taken == null) {
					var group = new SharedGroup(texts, reported, note);
					if (group.accept(member)) {
						known.push(group);
						taken = group;
					}
				}
			}
			members.push(member);
			groups.push(taken);
		}
		texts.clear();
	}

	/**
	 * The order to answer the requests in: a group at a time, as each group's compiler is held until its last member is answered.
	 */
	public function order():Array<Int> {
		var ordered:Array<Int> = [], done:Map<Int, Bool> = [];
		for (index in 0...members.length) {
			var group = groups[index];
			for (other in index...members.length)
				if (!done.exists(other) && (other == index || (group != null && groups[other] == group))) {
					done.set(other, true);
					ordered.push(other);
				}
		}
		return ordered;
	}

	/**
	 * Answers the request at `index`, writing its description and giving `report` its warnings, and returns whether it did. When
	 * not, nothing was written or reported, and a compiler of its own answers it.
	 */
	public function answer(index:Int, report:(String) -> Void):Bool {
		var member = members[index], group = groups[index];
		if (member == null || group == null || group.members.length < 2)
			return false;
		var warnings = group.answer(member);
		if (warnings == null)
			return false;
		if (warnings != "")
			report(warnings);
		return true;
	}

	static function shareable(request:CompilerRequest):Bool
		return request.noOutput && request.compileUnit == null && request.apiJsonOutput != null
			&& !request.apiStandardLibrary && !request.live && request.baseline == null && request.exports.length == 0
			&& request.queryStore.match(Off) && request.options.scriptModule == null
			&& request.entry == ModuleReachability.NO_ENTRY && BackendTargets.parse(request.target).match(HashLink);

	/** What requests must have in common to share a compiler, whatever their sources are. */
	static function profile(request:CompilerRequest):String
		return [request.target, request.buildMode, request.stdlib].concat(request.defines)
			.concat(["--"])
			.concat(SharedOptions.common(request.options))
			.join("\n");

	static function read(request:CompilerRequest, texts:SharedTexts):Null<SharedMember> {
		var member = new SharedMember(request),
			placer = new SourcePlacer(request.roots, request.packageRoots, request.dependencyRoots),
			projections:Map<String, {path:String, text:String}> = [];
		for (path in request.paths) {
			var place = placer.place(path, texts.read(path)), known = member.places.get(place.module);
			// Two files of one module: which one the program has is the compiler's to say.
			if (known != null && known.physical != place.physical)
				return null;
			member.places.set(place.module, place);
			member.files.set(place.module, path);
		}
		for (path in request.ffiProjections) {
			var text = texts.read(path), name = HxiProjectionProfile.parse(path, text).interfaceName;
			if (name == null || projections.exists(name))
				return null;
			projections.set(name, {path: path, text: text});
		}
		var dependencies:Array<String> = [];
		for (path in request.ffiInterfaces) {
			var text = texts.read(path), model = HxiParser.parse(path, text), projection = projections.get(model.name);
			if (member.interfaces.exists(model.name))
				return null;
			member.interfaces.set(model.name, {
				path: path,
				identity: text + "\n--projection--\n" + (projection == null ? "" : projection.text),
				projectionPath: projection == null ? null : projection.path
			});
			for (dependency in model.dependencies)
				dependencies.push(dependency);
		}
		for (name in dependencies)
			if (!member.interfaces.exists(name))
				return null;
		for (name in projections.keys())
			if (!member.interfaces.exists(name))
				return null;
		return member;
	}
}
