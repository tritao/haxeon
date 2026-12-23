package cli.lint;

import build.TargetLayout;
import build.generator.GeneratorBuild;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.AnalysisResult;
import compiler.SourcePackages;
import compiler.backend.BackendTargets;
import compiler.core.Diagnostic.CompileError;
import compiler.driver.SharedOptions;
import compiler.ffi.FfiRegistry.FfiConfiguration;
import compiler.ffi.hxi.HxiInterfaceOrder;
import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiProjectionProfile;
import compiler.modules.ModulePath;
import compiler.modules.SharedHelperModule;
import haxe.io.Path;
import project.CompilerInputs;
import project.ResolvedProject;
import project.ShaderInputs;
import sys.FileSystem;
import sys.io.File;

/** A file a workspace's lint reads as a source of one member. */
typedef LintSource = {
	final path:String;
	final relPath:String;
	final source:String;
	final module:String;

	/** Whether it belongs to a dependency of the member, not to its root package. */
	final dependency:Bool;
}

/** A source root of a member; `packageName` when its files belong to a package. */
private typedef LintRoot = {
	final path:String;
	final packageName:Null<String>;
	final dependency:Bool;
}

/**
 * One member of a workspace's lint (`TypedLint.findWorkspace`): what a compiler needs to type the files the member is linted
 * for, with its generated sources and FFI interfaces as the build left them.
 */
class LintMember {
	public final name:String;
	public final sources:Array<LintSource>;

	/** The modules of `sources`, the roots of the member's analysis. */
	public final modules:Array<String> = [];

	public final defines:Array<String>;
	public final options:CompileOptions;
	public final roots:Array<LintRoot> = [];

	/** Roots of sources a build generates for this member: FFI projections, `[[generate]]` modules and shaders. */
	public final generatedRoots:Array<String> = [];

	/** The FFI interfaces and projections, by path. */
	public final interfaces:Map<String, String> = [];

	public final projections:Map<String, String> = [];

	/** The inputs of `project`, whose generated sources are made first; `read` gives a file of `files` as the project names it. */
	public function new(name:String, project:ResolvedProject, layout:TargetLayout,
			sourcesOf:CompilerInputs->Array<LintSource>) {
		this.name = name;
		var inputs = CompilerInputs.of(project, layout);
		if (inputs.generatedSources.length > 0)
			GeneratorBuild.materialize(project, layout);
		for (path in inputs.ffiInterfaces)
			interfaces.set(path, File.getContent(path));
		for (path in inputs.ffiProjections)
			projections.set(path, File.getContent(path));
		for (ffi in inputs.generatedFfi) {
			if (!FileSystem.exists(ffi.interfacePath))
				continue;
			interfaces.set(ffi.interfacePath, File.getContent(ffi.interfacePath));
			var projRoot = ffi.projectionRoot;
			if (projRoot != null && FileSystem.exists(projRoot) && generatedRoots.indexOf(projRoot) < 0)
				generatedRoots.push(projRoot);
		}
		for (gen in inputs.generatedSources)
			if (FileSystem.exists(gen.outputPath) && generatedRoots.indexOf(gen.sourceRoot) < 0)
				generatedRoots.push(gen.sourceRoot);
		var generatedShaders = ShaderInputs.output(project.buildDirectory, layout.target());
		if (ShaderInputs.roots(project).length > 0 && FileSystem.exists(ShaderInputs.sources(generatedShaders))
			&& generatedRoots.indexOf(generatedShaders) < 0)
			generatedRoots.push(generatedShaders);
		defines = inputs.defines.concat(BackendTargets.defines(inputs.target));
		options = new CompileOptions().withNullSafety(inputs.nullSafety)
			.withSourcePackages(inputs.sourcePackages)
			.withWarnings(inputs.warnings([]))
			.withEscapingClosures(inputs.escapingClosures)
			.withCompatHaxe(inputs.compatHaxe);
		var dependencies:Map<String, Bool> = [for (root in inputs.dependencyRoots) root => true];
		for (root in inputs.roots)
			if (isDirectory(root))
				roots.push({path: root, packageName: null, dependency: dependencies.exists(root)});
		for (root in inputs.packageRoots)
			if (isDirectory(root.path))
				roots.push({path: root.path, packageName: root.packageName, dependency: true});
		sources = sourcesOf(inputs);
		for (source in sources)
			if (modules.indexOf(source.module) < 0)
				modules.push(source.module);
	}

	static function isDirectory(path:String):Bool
		return FileSystem.exists(path) && FileSystem.isDirectory(path);

	/** The files of each root read so far, which many members share. */
	static final listed:Map<String, Array<String>> = [];

	var heldFiles:Null<Map<String, String>> = null;
	var nameUses:Null<NameUses> = null;

	/** The `.hx` files the member's roots hold, by package and path in the root: one name for two files is an error in a compile. */
	public function held():Map<String, String> {
		var known = heldFiles;
		if (known != null)
			return known;
		var result:Map<String, String> = [];
		for (root in roots) {
			var base = canonicalPath(root.path), names = listed.get(base);
			if (names == null) {
				names = [];
				list(base, "", names);
				listed.set(base, names);
			}
			for (name in names)
				result.set((root.packageName ?? "") + "=" + name, base + "/" + name);
		}
		heldFiles = result;
		return result;
	}

	public function names():NameUses {
		var known = nameUses;
		if (known == null)
			nameUses = known = NameUses.of(held());
		return known;
	}

	static function list(root:String, within:String, into:Array<String>):Void {
		for (entry in FileSystem.readDirectory(root + "/" + within)) {
			var path = within + entry;
			if (StringTools.endsWith(entry, ".hx"))
				into.push(path);
			else if (entry.indexOf(".") < 0 && FileSystem.isDirectory(root + "/" + path))
				list(root, path + "/", into);
		}
	}

	public static function canonicalPath(path:String):String {
		var absolute = SourcePackages.absolute(path);
		return Path.normalize(FileSystem.exists(absolute) ? FileSystem.fullPath(absolute) : absolute);
	}

	/** A compiler of the member alone, holding its sources. */
	public function compiler(stdlib:String):Compiler {
		var made = new Compiler(stdlib, null, configuration(interfaces, projections));
		made.configure(name, name, defines);
		made.options = options;
		for (root in roots)
			if (root.packageName == null)
				made.addSourceRoot(root.path, root.dependency);
		for (root in generatedRoots)
			if (isDirectory(root))
				made.addSourceRoot(root);
		for (root in roots) {
			var packageName = root.packageName;
			if (packageName != null)
				made.addPackageSourceRoot(packageName, root.path, root.dependency);
		}
		for (source in sources)
			made.update(source.relPath, source.source, source.module, source.path, source.dependency);
		return made;
	}

	public static function configuration(interfaces:Map<String, String>,
			projections:Map<String, String>):FfiConfiguration {
		var interfacePaths = [for (path in interfaces.keys()) path],
			projectionPaths = [for (path in projections.keys()) path];
		interfacePaths.sort(Reflect.compare);
		projectionPaths.sort(Reflect.compare);
		return new FfiConfiguration(HxiInterfaceOrder.dependenciesFirst([
			for (path in interfacePaths)
				{path: path, text: interfaces.get(path) ?? ""}
		]),
			[for (path in projectionPaths) {path: path, text: projections.get(path) ?? ""}]);
	}

	/** Types the member's modules with `compiler`: its own (`compiler`), or one that has the sources of others too. */
	public static function analyze(compiler:Compiler, modules:Array<String>):AnalysisResult
		return compiler.analyze(modules[0], null, {
			requireEntry: false,
			roots: modules,
			repairsSyntax: true,
			indexSemantics: false
		});
}

/** An FFI interface of a member, by its name: its text with its projection's, and their paths. */
private typedef LintInterface = {
	final identity:String;
	final path:String;
	final projectionPath:Null<String>;
}

/**
 * What a member's sources may see of modules of no package. An unqualified name is also looked for among those, so another
 * member's module of the name of, say, an enum's constructor joins the program of sources that never meant it, which
 * `LintGroup.isOwn` then refuses. This keeps such members apart beforehand; a name it misses costs time, not an answer.
 */
private class NameUses {
	/** By file: the capitalized names in it that no `.` precedes, outside comments. */
	static final read:Map<String, Array<String>> = [];

	/** The member's own modules of no package. */
	public final held:Array<String> = [];

	/** The names its sources have and `held` has not. */
	public final mentioned:Array<String> = [];

	function new() {}

	/** The indexes of `members`, those whose names clash with the fewest others' first: they fit one group. */
	public static function calmestFirst(members:Array<LintMember>):Array<Int> {
		var uses = [for (member in members) member.names()],
			clashes = [for (_ in members) 0],
			holders:Map<String, Array<Int>> = [];
		for (index in 0...uses.length)
			for (name in uses[index].held) {
				var known = holders.get(name);
				if (known == null)
					holders.set(name, known = []);
				known.push(index);
			}
		for (index in 0...uses.length) {
			var met:Map<Int, Bool> = [];
			for (name in uses[index].mentioned)
				for (holder in holders.get(name) ?? [])
					met.set(holder, true);
			for (holder in met.keys()) {
				clashes[index]++;
				clashes[holder]++;
			}
		}
		var order = [for (index in 0...members.length) index];
		order.sort((left, right) -> clashes[left] == clashes[right] ? left - right : clashes[left] - clashes[right]);
		return order;
	}

	/** Of the files `holds`, by package and path in the root (`LintMember.held`). */
	public static function of(holds:Map<String, String>):NameUses {
		var uses = new NameUses(), known:Map<String, Bool> = [];
		for (key => path in holds) {
			// A flat package's files are at the top of its root, and name their package.
			if (key.indexOf("/", key.indexOf("=")) >= 0 || ModulePath.declaredPackage(File.getContent(path)) != "")
				continue;
			var name = Path.withoutExtension(key.substr(key.indexOf("=") + 1));
			if (!known.exists(name)) {
				known.set(name, true);
				uses.held.push(name);
			}
		}
		for (path in holds)
			for (name in namesIn(path))
				if (!known.exists(name)) {
					known.set(name, true);
					uses.mentioned.push(name);
				}
		return uses;
	}

	static function namesIn(path:String):Array<String> {
		var cached = read.get(path);
		if (cached != null)
			return cached;
		var text = File.getContent(path), names:Map<String, Bool> = [], at = 0, previous = 0;
		while (at < text.length) {
			var code = StringTools.fastCodeAt(text, at);
			if (code == "/".code && at + 1 < text.length) {
				var next = StringTools.fastCodeAt(text, at + 1),
					end = next == "/".code ? text.indexOf("\n", at) : next == "*".code ? text.indexOf("*/",
						at + 2) : at;
				if (end != at) {
					if (end < 0)
						break;
					at = end + 1;
					continue;
				}
			}
			if (!isNamePart(code)) {
				previous = code;
				at++;
				continue;
			}
			var start = at;
			while (at < text.length && isNamePart(StringTools.fastCodeAt(text, at)))
				at++;
			if (code >= "A".code && code <= "Z".code && previous != ".".code)
				names.set(text.substring(start, at), true);
			previous = 0;
		}
		var found = [for (name in names.keys()) name];
		read.set(path, found);
		return found;
	}

	static function isNamePart(code:Int):Bool
		return code >= "a".code && code <= "z".code || code >= "A".code && code <= "Z".code || code == "_".code
			|| code >= "0".code && code <= "9".code;
}

/** The members one compiler types together. */
private class LintGroup {
	public final members:Array<LintMember> = [];

	/** Each linted module's file. */
	final files:Map<String, String> = [];

	/** Each file the members' roots hold, by its package and its path in its root. */
	final held:Map<String, String> = [];

	/** The modules of no package the members' roots hold, which a name in any source may mean. */
	final unpackaged:Map<String, Bool> = [];

	/** The names in the members' sources that none of the member's own such modules has. */
	final mentioned:Map<String, Bool> = [];

	/** Each generated file's text, by its path in its root, and the digest of the root it is in. */
	final generated:Map<String, String> = [];

	/** The first root of each content, which stands in for the others. */
	final standIns:Map<String, String> = [];

	/** By generated root: the root read in its place. */
	final canonical:Map<String, String> = [];

	final interfaces:Map<String, LintInterface> = [];
	final interfacesOf:Array<Map<String, LintInterface>> = [];

	public function new() {}

	/** Takes `member` in, unless it gives a module, a generated file, an FFI interface or a package another meaning than one here. */
	public function accept(member:LintMember):Bool {
		for (source in member.sources) {
			var known = files.get(source.module);
			if (known != null && known != source.path)
				return false;
		}
		if (members.length > 0 && !SharedOptions.samePackages(members[0].options, member.options))
			return false;
		for (other in members)
			if (!SharedOptions.samePackages(other.options, member.options))
				return false;
		var holds = member.held();
		for (name => path in holds) {
			var known = held.get(name);
			if (known != null && known != path)
				return false;
		}
		var names = member.names();
		for (name in names.held)
			if (mentioned.exists(name))
				return false;
		for (name in names.mentioned)
			if (unpackaged.exists(name))
				return false;
		var own = interfacesIn(member);
		if (own == null)
			return false;
		for (name => shared in own) {
			var known = interfaces.get(name);
			if (known != null && known.identity != shared.identity)
				return false;
		}
		var contents:Map<String, String> = [];
		for (root in member.generatedRoots) {
			var held = filesUnder(root), digest = [for (file in held) file.path + "\n" + file.text].join("\n");
			for (file in held) {
				var known = generated.get(file.path);
				if (known != null && known != digest)
					return false;
			}
			contents.set(root, digest);
		}
		for (source in member.sources)
			files.set(source.module, source.path);
		for (name => path in holds)
			held.set(name, path);
		for (name in names.held)
			unpackaged.set(name, true);
		for (name in names.mentioned)
			mentioned.set(name, true);
		for (name => shared in own)
			if (!interfaces.exists(name))
				interfaces.set(name, shared);
		for (root in member.generatedRoots) {
			var digest = contents.get(root) ?? "";
			for (file in filesUnder(root))
				generated.set(file.path, digest);
			if (!standIns.exists(digest))
				standIns.set(digest, root);
			canonical.set(root, standIns.get(digest) ?? root);
		}
		members.push(member);
		interfacesOf.push(own);
		return true;
	}

	/** The `.hx` files under `root`, sorted, each by its path there. */
	static function filesUnder(root:String, within:String = ""):Array<{path:String, text:String}> {
		var result:Array<{path:String, text:String}> = [];
		if (!FileSystem.exists(root) || !FileSystem.isDirectory(root))
			return result;
		var entries = FileSystem.readDirectory(root);
		entries.sort(Reflect.compare);
		for (entry in entries) {
			var path = Path.join([root, entry]);
			if (FileSystem.isDirectory(path)) {
				for (file in filesUnder(path, within + entry + "/"))
					result.push(file);
			} else if (StringTools.endsWith(entry, ".hx"))
				result.push({path: within + entry, text: File.getContent(path)});
		}
		return result;
	}

	/** The member's FFI interfaces by name; null when they are not whole, which its own compiler reports. */
	static function interfacesIn(member:LintMember):Null<Map<String, LintInterface>> {
		var projections:Map<String, {path:String, text:String}> = [],
			result:Map<String, LintInterface> = [],
			needed:Array<String> = [];
		for (path => text in member.projections) {
			var name = HxiProjectionProfile.parse(path, text).interfaceName;
			if (name == null || projections.exists(name))
				return null;
			projections.set(name, {path: path, text: text});
		}
		for (path => text in member.interfaces) {
			var model = HxiParser.parse(path, text), projection = projections.get(model.name);
			if (result.exists(model.name))
				return null;
			result.set(model.name, {
				identity: text + "\n--projection--\n" + (projection == null ? "" : projection.text),
				path: path,
				projectionPath: projection == null ? null : projection.path
			});
			for (dependency in model.dependencies)
				needed.push(dependency);
		}
		for (name in projections.keys())
			needed.push(name);
		for (name in needed)
			if (!result.exists(name))
				return null;
		return result;
	}

	/** The members that need a compiler of their own whatever others are beside them: with a finding, or an error in a file they lint. */
	public final reporting:Array<LintMember> = [];

	/** How many times the group leaves out the members with an error and types the others, before it gives up. */
	static inline final ATTEMPTS = 8;

	/**
	 * The members whose own analysis would find nothing and fail on nothing. Every member's modules are typed at once: a member
	 * is clean when its part of that program is the program it has alone (`isOwn`), and no finding `findings` gives is in it.
	 */
	public function clean(stdlib:String, findings:AnalysisResult->Array<String>):Array<LintMember> {
		var texts:Map<String, String> = [], profiles:Map<String, String> = [];
		for (shared in interfaces) {
			var projection = shared.projectionPath;
			for (member in members) {
				if (member.interfaces.exists(shared.path))
					texts.set(shared.path, member.interfaces.get(shared.path) ?? "");
				if (projection != null && member.projections.exists(projection))
					profiles.set(projection, member.projections.get(projection) ?? "");
			}
		}
		var generatedRoots = [for (root in standIns) root],
			options = SharedOptions.merge([for (member in members) member.options], generatedRoots),
			compiler = new Compiler(stdlib, null, LintMember.configuration(texts, profiles));
		compiler.configure("workspace", "workspace", members[0].defines);
		compiler.options = options.options;
		addRoots(compiler, generatedRoots);
		for (member in members)
			for (source in member.sources)
				compiler.update(source.relPath, source.source, source.module, source.path, source.dependency);
		var typed = [for (index in 0...members.length) index], result:Null<AnalysisResult> = null;
		for (_ in 0...ATTEMPTS) {
			if (typed.length < 2)
				break;
			var modules:Array<String> = [];
			for (index in typed)
				for (module in members[index].modules)
					modules.push(module);
			try {
				result = LintMember.analyze(compiler, modules);
				break;
			} catch (error:CompileError) {
				var sound = soundIn(typed, error);
				if (sound.length == typed.length)
					break;
				leaveOut(compiler, typed, sound);
				typed = sound;
			}
		}
		var analysis = result, proven:Array<LintMember> = [];
		if (analysis != null) {
			var implied = analysis.impliedModules ?? [],
				found:Map<String, Bool> = [for (path in findings(analysis)) path => true],
				holders:Map<String, Array<compiler.modules.ModuleSourceLoader.HeldModule>> = [];
			for (index in typed) {
				var program = compiler.programOf(members[index].modules, implied);
				if (anyFound(compiler, program, found))
					reporting.push(members[index]);
				else if (isOwn(index, compiler, options, program, holders))
					proven.push(members[index]);
			}
		}
		compiler.retireSources();
		compiler.close();
		return proven;
	}

	/** Adds every member's roots: as a dependency's only where each member that has the root has it as one, which types least of it. */
	function addRoots(compiler:Compiler, generatedRoots:Array<String>):Void {
		var dependency:Map<String, Bool> = [], order:Array<LintRoot> = [];
		function key(root:LintRoot):String
			return (root.packageName ?? "") + "=" + root.path;
		for (member in members)
			for (root in member.roots) {
				var known = dependency.get(key(root));
				if (known == null)
					order.push(root);
				dependency.set(key(root), root.dependency && known != false);
			}
		for (root in order)
			if (root.packageName == null)
				compiler.addSourceRoot(root.path, dependency.get(key(root)) == true);
		for (root in generatedRoots)
			if (FileSystem.exists(root) && FileSystem.isDirectory(root))
				compiler.addSourceRoot(root);
		for (root in order) {
			var packageName = root.packageName;
			if (packageName != null)
				compiler.addPackageSourceRoot(packageName, root.path, dependency.get(key(root)) == true);
		}
	}

	/**
	 * The members of `typed` that may type without the ones `error` is about: those that lint a file it is in or, when none does,
	 * those with such a file under a root. An error in no file is about every member.
	 */
	function soundIn(typed:Array<Int>, error:CompileError):Array<Int> {
		var paths:Array<String> = [];
		for (diagnostic in error.diagnostics) {
			var path = LintMember.canonicalPath(diagnostic.span.file.physicalPath);
			if (!FileSystem.exists(path))
				return [];
			paths.push(path);
		}
		var sound:Array<Int> = [];
		for (index in typed)
			if (lints(members[index], paths))
				reporting.push(members[index]);
			else
				sound.push(index);
		return sound.length < typed.length ? sound : [for (index in typed) if (!holds(members[index], paths)) index];
	}

	static function lints(member:LintMember, paths:Array<String>):Bool {
		for (source in member.sources)
			if (paths.indexOf(LintMember.canonicalPath(source.path)) >= 0)
				return true;
		return false;
	}

	static function holds(member:LintMember, paths:Array<String>):Bool {
		for (root in member.roots) {
			var directory = Path.addTrailingSlash(LintMember.canonicalPath(root.path));
			for (path in paths)
				if (StringTools.startsWith(path, directory))
					return true;
		}
		return false;
	}

	/** Takes the sources only members of `typed` outside `sound` lint out of `compiler`: one may be a file others read by another name. */
	function leaveOut(compiler:Compiler, typed:Array<Int>, sound:Array<Int>):Void {
		var kept:Map<String, Bool> = [];
		for (index in sound)
			for (module in members[index].modules)
				kept.set(module, true);
		for (index in typed)
			if (sound.indexOf(index) < 0)
				for (module in members[index].modules)
					if (!kept.exists(module))
						compiler.removeModule(module);
	}

	static function anyFound(compiler:Compiler, program:Array<String>, found:Map<String, Bool>):Bool {
		for (name in program) {
			var state = compiler.modules.get(name);
			if (state != null && found.exists(SourcePackages.absolute(state.source.physicalPath)))
				return true;
		}
		return false;
	}

	/**
	 * Whether `program`, the modules member `index` reaches, is what its own compiler would have: each is the standard library's,
	 * one of its linted sources, one its FFI interfaces are projected into, or the only file its roots hold under the name, with the
	 * settings its own options give it.
	 */
	function isOwn(index:Int, compiler:Compiler, options:SharedOptions, program:Array<String>,
			holders:Map<String, Array<compiler.modules.ModuleSourceLoader.HeldModule>>):Bool {
		var member = members[index],
			linted:Map<String, String> = [for (source in member.sources) source.module => source.path],
			projected:Map<String, Bool> = [],
			packages = new SourcePackages(member.options.sourcePackages),
			rootKeys:Map<String, Bool> = [];
		for (name in interfacesOf[index].keys())
			for (file in compiler.ffi.projectedFiles(name))
				projected.set(ModulePath.fromFile(file), true);
		for (root in member.roots)
			rootKeys.set((root.packageName ?? "") + "=" + LintMember.canonicalPath(root.path), true);
		var standInFor:Map<String, String> = [];
		for (root in member.generatedRoots) {
			var read = LintMember.canonicalPath(canonical.get(root) ?? root);
			rootKeys.set("=" + read, true);
			standInFor.set(read, LintMember.canonicalPath(root));
		}
		for (name in program) {
			// The helpers of types no declaration owns are every program's.
			if (name == SharedHelperModule.NAME)
				continue;
			var state = compiler.modules.get(name);
			if (state == null)
				return false;
			var source = state.source,
				standard = source.isStandardLibrarySource,
				file = source.physicalPath,
				ownFile = file;
			if (linted.exists(name)) {
				if (linted.get(name) != file)
					return false;
			} else if (projected.exists(name) && !Path.isAbsolute(file)) {
				// The interface is the member's as well, with the same text.
			} else {
				var held = holders.get(name);
				if (held == null)
					holders.set(name, held = compiler.rootsHolding(name));
				var taken:Null<String> = null;
				for (holder in held) {
					var own = rootKeys.exists((holder.packageName ?? "") + "=" + holder.root);
					if (holder.standard) {
						// The standard library's comes before any other.
						taken = holder.path;
						break;
					}
					if (!own)
						continue;
					if (taken != null && taken != holder.path)
						return false;
					taken = holder.path;
					var root = standInFor.get(holder.root);
					if (root != null)
						ownFile = root + holder.path.substr(holder.root.length);
				}
				if (taken == null || LintMember.canonicalPath(taken) != LintMember.canonicalPath(file))
					return false;
			}
			if (!options.agree(member.options, packages, name, ownFile, file, standard))
				return false;
		}
		return true;
	}
}

/**
 * Finds the members of a workspace whose lint has nothing to say, without a compiler for each: members reach much the same
 * modules, which each compiler would parse and type again (`TypedLint.findWorkspace`). It never reports. A member with a
 * finding, an error or anything that could differ in a compile of its own is linted by one, so what is printed is always
 * that compile's.
 */
class SharedLint {
	/**
	 * How many times the members not proven are typed together again. Beside others a name may mean more than in the member's own
	 * program (a module of no package, which every member's sources see), until those that bring it are proven and gone.
	 */
	static inline final ROUNDS = 4;

	/** After this many members typed with others, typing goes on only while it proves most: a rule may find something everywhere. */
	static inline final TRIAL = 12;

	/** The members of `members` proven clean; `findings` gives the linted files the rule finds something in. */
	public static function clean(members:Array<LintMember>, stdlib:String,
			findings:AnalysisResult->Array<String>):Array<LintMember> {
		var proven:Array<LintMember> = [],
			pending = [for (member in members) if (member.modules.length > 0) member],
			tried = 0;
		for (_ in 0...ROUNDS) {
			var known = proven.length, reporting:Array<LintMember> = [];
			for (group in groupsOf(pending)) {
				if (group.members.length < 2)
					continue;
				try {
					for (member in group.clean(stdlib, findings))
						proven.push(member);
				} catch (_:haxe.Exception) {
					// Two members' files under one name, say: each member's own compiler decides.
				}
				for (member in group.reporting)
					reporting.push(member);
				tried += group.members.length;
				if (tried >= TRIAL && proven.length * 2 < tried)
					return proven;
			}
			if (proven.length == known)
				break;
			pending = [for (member in pending) if (proven.indexOf(member) < 0 && reporting.indexOf(member) < 0) member];
		}
		return proven;
	}

	/** `members` in groups one compiler can hold; without those whose inputs do not parse, which their own compiler reports. */
	static function groupsOf(members:Array<LintMember>):Array<LintGroup> {
		var groups:Array<{profile:String, group:LintGroup}> = [];
		for (index in NameUses.calmestFirst(members)) {
			var member = members[index],
				profile = member.defines.concat(["--"]).concat(SharedOptions.common(member.options)).join("\n"),
				taken = false;
			try {
				for (entry in groups)
					if (!taken && entry.profile == profile)
						taken = entry.group.accept(member);
				if (!taken) {
					var group = new LintGroup();
					if (group.accept(member))
						groups.push({profile: profile, group: group});
				}
			} catch (_:haxe.Exception) {
				// An FFI interface that does not parse, say.
			}
		}
		return [for (entry in groups) entry.group];
	}
}
