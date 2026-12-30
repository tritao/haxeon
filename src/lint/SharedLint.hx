package lint;

import platform.HostFiles;
import build.LiveEntryPoints;
import build.generator.GeneratorBuild;
import compiler.CompileOptions;
import compiler.CompilerBase;
import compiler.CompilerBase.AnalysisResult;
import compiler.SourcePackages;
import compiler.backend.BackendTargets;
import compiler.core.Diagnostic.CompileError;
import compiler.core.TextDigest;
import compiler.driver.SharedOptions;
import compiler.ffi.FfiRegistry.FfiConfiguration;
import compiler.ffi.hxi.HxiInterfaceOrder;
import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiProjectionProfile;
import compiler.modules.ModulePath;
import compiler.modules.ModuleReachability;
import compiler.modules.SharedHelperModule;
import compiler.service.UnreachableFunctions;
import compiler.service.UnreachableFunctions.UnreachableAnalysis;
import compiler.core.Paths;
import lint.LintCompilers.ReachabilityAnswer;
import platform.TargetLayout;
import project.CompilerInputs;
import project.ResolvedProject;
import project.ShaderInputs;
import std.regex.Regex;

/** One member scheduled into a shared `unreachable` lint pass (`SharedLint.analyzeUnreachable`). */
typedef UnreachableMemberSpec = {
	final index:Int;
	final member:LintMember;
	final entryModule:Null<String>;
	final roots:Array<String>;
	final recordCandidates:Bool;
}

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
			sourcesOf:(CompilerInputs) -> Array<LintSource>, ?fileCache:Map<String, String>) {
		this.name = name;
		this.fileCache = fileCache;
		var inputs = CompilerInputs.of(project, layout);
		if (inputs.generatedSources.length > 0)
			GeneratorBuild.materialize(project, layout);
		for (path in inputs.ffiInterfaces)
			interfaces.set(path, textOf(path, fileCache));
		for (path in inputs.ffiProjections)
			projections.set(path, textOf(path, fileCache));
		for (ffi in inputs.generatedFfi) {
			if (!HostFiles.exists(ffi.interfacePath))
				continue;
			interfaces.set(ffi.interfacePath, textOf(ffi.interfacePath, fileCache));
			var projRoot = ffi.projectionRoot;
			if (projRoot != null && HostFiles.exists(projRoot) && generatedRoots.indexOf(projRoot) < 0)
				generatedRoots.push(projRoot);
		}
		for (gen in inputs.generatedSources)
			if (HostFiles.exists(gen.outputPath) && generatedRoots.indexOf(gen.sourceRoot) < 0)
				generatedRoots.push(gen.sourceRoot);
		var generatedShaders = ShaderInputs.output(project.buildDirectory, layout.target());
		if (ShaderInputs.roots(project).length > 0 && HostFiles.exists(ShaderInputs.sources(generatedShaders))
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

	/** The text of the file at `path`, as this run first read it when its members share what they read. */
	public function readFile(path:String):String
		return textOf(path, fileCache);

	static function textOf(path:String, cache:Null<Map<String, String>>):String {
		if (cache == null)
			return HostFiles.readText(path);
		var cached = cache.get(path);
		if (cached != null)
			return cached;
		var text = HostFiles.readText(path);
		cache.set(path, text);
		return text;
	}

	static function isDirectory(path:String):Bool
		return HostFiles.exists(path) && HostFiles.isDirectory(path);

	/** The `.hx` files of each root read so far (with their declared package), which many members share. */
	static final listed:Map<String, Array<{rel:String, path:String, declared:String}>> = [];

	/** Forgets what the roots held: a process that lints more than once does so between two runs. */
	@:allow(lint.SharedLint)
	static function forgetListed():Void
		listed.clear();

	final fileCache:Null<Map<String, String>>;
	var identity:Null<String> = null;
	var heldFiles:Null<Map<String, String>> = null;
	var nameUses:Null<NameUses> = null;

	/**
	 * The modules the member's roots actually hold under `ModuleSourceLoader`'s package rules, keyed by canonical module
	 * name: two roots only collide in a shared compiler when they map the same module name to different files.
	 */
	public function held():Map<String, String> {
		var known = heldFiles;
		if (known != null)
			return known;
		var result:Map<String, String> = [];
		for (root in roots) {
			var base = canonicalPath(root.path), entries = listed.get(base);
			if (entries == null) {
				entries = [];
				list(base, "", entries);
				listed.set(base, entries);
			}
			var pkg = root.packageName;
			for (entry in entries) {
				var mod = moduleHeldByRoot(entry.rel, entry.declared, pkg);
				if (mod != null)
					result.set(mod, entry.path);
			}
		}
		heldFiles = result;
		return result;
	}

	static function moduleHeldByRoot(rel:String, declared:String, packageName:Null<String>):Null<String> {
		if (rel == "import.hx" || rel.endsWith("/import.hx"))
			return null;
		var relative = ModulePath.fromFile(rel),
			parts = relative.splitOnceLast("."),
			relPkg = parts == null ? "" : parts.before;
		if (packageName == null)
			return declared.isEmpty() || declared == relPkg ? relative : null;
		if ((relPkg == packageName || relPkg.startsWith(packageName + "."))
			&& (declared.isEmpty() || declared == relPkg))
			return relative;
		if (declared.isEmpty())
			return null;
		var scoped = ModulePath.inPackageRoot(relative, packageName, declared),
			scopedParts = scoped.splitOnceLast("."),
			scopedPkg = scopedParts == null ? "" : scopedParts.before;
		return (scopedPkg == declared
			&& (scopedPkg == packageName || scopedPkg.startsWith(packageName + ".")))
			? scoped : null;
	}

	public function names():NameUses {
		var known = nameUses;
		if (known == null)
			nameUses = known = NameUses.of(held());
		return known;
	}

	static function list(root:String, within:String, into:Array<{rel:String, path:String, declared:String}>):Void {
		for (entry in HostFiles.readDirectory(root + "/" + within)) {
			var path = within + entry;
			if (entry.endsWith(".hx")) {
				var full = root + "/" + path;
				into.push({rel: path, path: full, declared: ModulePath.declaredPackage(HostFiles.readText(full))});
			} else if (!entry.contains(".") && HostFiles.isDirectory(root + "/" + path))
				list(root, path + "/", into);
		}
	}

	public static function canonicalPath(path:String):String {
		var absolute = SourcePackages.absolute(path);
		return Paths.normalize(HostFiles.exists(absolute) ? HostFiles.fullPath(absolute) : absolute);
	}

	/**
	 * What a compiler of the member is made of beside the text of its sources, which `LintCompilers` finds it by: the files its
	 * roots hold are named, since a new one may take a name another had.
	 */
	public function key(stdlib:String):String {
		var known = identity;
		if (known != null)
			return known;
		var parts = [stdlib, name];
		function section(entries:Array<String>):Void {
			parts.push('${entries.length}');
			for (entry in entries)
				parts.push(entry);
		}
		section(defines);
		section(options.arguments());
		section([
			for (root in roots)
				'${root.packageName ?? ""}=${root.path}=${root.dependency}'
		]);
		for (files in [held(), interfaces, projections]) {
			var entries = [for (key => value in files) key + "=" + value];
			std.Comparison.sort(entries);
			section(entries);
		}
		for (root in generatedRoots)
			section([root].concat([for (file in LintGroup.filesUnder(root)) file.path + "=" + file.text]));
		return identity = TextDigest.sha256(parts.join("\n"));
	}

	/** What `unreachable` is asked of the member and all it reads but texts, which `LintCompilers.recall` finds its answer by. */
	public function reachabilityKey(stdlib:String, entryModule:Null<String>, roots:Array<String>, judged:Bool):String
		return [
			key(stdlib),
			entryModule ?? "",
			judged ? "judged" : "reached",
			roots.join(",")
		].concat([
			for (source in sources)
				'${source.module}=${source.path}=${source.relPath}=${source.dependency}'
		]).join("\n");

	/** The text of each of the member's sources, by its path. */
	public function addTexts(texts:Map<String, String>):Void
		for (source in sources)
			texts.set(source.path, source.source);

	/** A compiler of the member alone, holding its sources: the one `warm` keeps for it, if any. */
	public function compiler(stdlib:String, ?warm:LintCompilers):CompilerBase {
		if (warm == null)
			return makeCompiler(stdlib);
		var made = warm.take("member\n" + key(stdlib), readFile, () -> makeCompiler(stdlib));
		// A kept one has the sources of the rule before, which may read other files of the member.
		addSources(made);
		return made;
	}

	function addSources(compiler:CompilerBase):Void
		for (source in sources)
			compiler.update(source.relPath, source.source, source.module, source.path, source.dependency);

	function makeCompiler(stdlib:String):CompilerBase {
		var made = new CompilerBase(stdlib, compiler.compilation.AllBackendsRegistry.instance, null,
			configuration(interfaces, projections));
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
		addSources(made);
		return made;
	}

	public static function configuration(interfaces:Map<String, String>,
			projections:Map<String, String>):FfiConfiguration {
		var interfacePaths = [for (path in interfaces.keys()) path],
			projectionPaths = [for (path in projections.keys()) path];
		std.Comparison.sort(interfacePaths);
		std.Comparison.sort(projectionPaths);
		return new FfiConfiguration(HxiInterfaceOrder.dependenciesFirst([
			for (path in interfacePaths)
				{path: path, text: interfaces.get(path) ?? ""}
		]),
			[for (path in projectionPaths) {path: path, text: projections.get(path) ?? ""}]);
	}

	/** Types the member's modules with `compiler`: its own (`compiler`), or one that has the sources of others too. */
	public static function analyze(compiler:CompilerBase, modules:Array<String>):AnalysisResult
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

	/** Forgets the names of the files read, as `LintMember.forgetListed` does the files. */
	public static function forget():Void
		read.clear();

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

	/** Of the modules `holds`, by canonical module name (`LintMember.held`). */
	public static function of(holds:Map<String, String>):NameUses {
		var uses = new NameUses(), known:Map<String, Bool> = [];
		for (moduleName => _ in holds) {
			if (moduleName.contains("."))
				continue;
			if (!known.exists(moduleName)) {
				known.set(moduleName, true);
				uses.held.push(moduleName);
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
		var found = capitalized(HostFiles.readText(path), false);
		read.set(path, found);
		return found;
	}

	/** The capitalized names in `text` outside comments, each once; those after a `.` only when `qualified`. */
	public static function capitalized(text:String, qualified:Bool):Array<String> {
		var names:Map<String, Bool> = [], at = 0, previous = 0;
		var bytes = text.utf8Bytes(), length = bytes.length;
		while (at < length) {
			var code = bytes.get(at);
			if (code == "/".code && at + 1 < length) {
				var next = bytes.get(at + 1);
				if (next == "/".code) {
					var end = at;
					while (end < length && bytes.get(end) != "\n".code)
						end++;
					if (end == length)
						break;
					at = end + 1;
					continue;
				}
				if (next == "*".code) {
					var end = at + 2;
					while (end + 1 < length && !(bytes.get(end) == "*".code && bytes.get(end + 1) == "/".code))
						end++;
					if (end + 1 >= length)
						break;
					// The closing "/" is read again as the code after the comment.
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
			while (at < length && isNamePart(bytes.get(at)))
				at++;
			if (code >= "A".code && code <= "Z".code && (qualified || previous != ".".code))
				names.set(text.slice(bytes.textIndex(start), bytes.textIndex(at)), true);
			previous = 0;
		}
		return [for (name in names.keys()) name];
	}

	static function isNamePart(code:Int):Bool
		return (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code) || code == "_".code
			|| (code >= "0".code && code <= "9".code);
}

/**
 * Which modules of a compiler may read which, told from the names in their text alone: a module reads those whose name, or that of a
 * type they declare, it mentions. It may say so of modules that do not, and miss one that does, so it only picks what is worth
 * typing together (`TypedLint.typeTogether`).
 */
class ModuleMentions {
	/** By name: the modules it may be of. */
	final declaring:Map<String, Array<String>> = [];

	/** By module: the capitalized names in its text. */
	final mentioned:Map<String, Array<String>> = [];

	public function new(compiler:CompilerBase) {
		for (name => state in compiler.modules) {
			if (state.source.isStandardLibrarySource)
				continue;
			var text = state.source.text, declared = [compiler.core.QualifiedName.last(name)];
			mentioned.set(name, NameUses.capitalized(text, true));
			var types =
				Regex.compile("\\b(class|enum|interface|typedef|abstract|struct)\\s+([A-Z][A-Za-z0-9_]*)").unwrap();
			for (found in types.findAll(text))
				declared.push(found.group(2) ?? "");
			for (type in declared) {
				var modules = declaring.get(type);
				if (modules == null)
					declaring.set(type, modules = []);
				if (modules.indexOf(name) < 0)
					modules.push(name);
			}
		}
	}

	/** Those of `modules` that reach none of `broken`, as far as their text tells. */
	public function apartFrom(modules:Array<String>, broken:Array<String>):Array<String> {
		var readers:Map<String, Array<String>> = [];
		for (reader => names in mentioned)
			for (name in names)
				for (module in declaring.get(name) ?? []) {
					var known = readers.get(module);
					if (known == null)
						readers.set(module, known = []);
					known.push(reader);
				}
		var reaching:Map<String, Bool> = [], pending = broken.copy();
		while (pending.length > 0) {
			var name = pending.pop();
			if (name == null || reaching.exists(name))
				continue;
			reaching.set(name, true);
			for (reader in readers.get(name) ?? [])
				pending.push(reader);
		}
		return [for (module in modules) if (!reaching.exists(module)) module];
	}
}

/** Per-run caches shared across `LintGroup` construction within a single `SharedLint` call. */
private class GroupCaches {
	public final generatedFiles:Map<String, {files:Array<{path:String, text:String}>, digest:String}> = [];
	public final parsedInterfaces:Map<String, {name:String, dependencies:Array<String>}> = [];
	public final parsedProjections:Map<String, Null<String>> = [];

	public function new() {}
}

/** The members one compiler types together. */
private class LintGroup {
	public final members:Array<LintMember> = [];
	final caches:GroupCaches;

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

	public function new(caches:GroupCaches) {
		this.caches = caches;
	}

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
		var own = interfacesIn(member, caches);
		if (own == null)
			return false;
		for (name => shared in own) {
			var known = interfaces.get(name);
			if (known != null && known.identity != shared.identity)
				return false;
		}
		var contents:Map<String, {files:Array<{path:String, text:String}>, digest:String}> = [];
		for (root in member.generatedRoots) {
			var entry = cachedFilesUnder(root, caches);
			var escapes = member.options.escapesByDefault(root + "/_.hx", false);
			var keyDigest = (escapes ? "E:" : "B:") + entry.digest;
			for (file in entry.files) {
				var known = generated.get(file.path);
				if (known != null && known != keyDigest)
					return false;
			}
			contents.set(root, {files: entry.files, digest: keyDigest});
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
			var entry = contents.get(root);
			if (entry == null)
				continue;
			for (file in entry.files)
				generated.set(file.path, entry.digest);
			if (!standIns.exists(entry.digest))
				standIns.set(entry.digest, root);
			canonical.set(root, standIns.get(entry.digest) ?? root);
		}
		members.push(member);
		interfacesOf.push(own);
		return true;
	}

	static function cachedFilesUnder(root:String,
			caches:GroupCaches):{
				files:Array<{path:String, text:String}>,
				digest:String
			} {
		var key = LintMember.canonicalPath(root);
		var cached = caches.generatedFiles.get(key);
		if (cached != null)
			return cached;
		var held = filesUnder(root);
		var digest = [for (file in held) file.path + "\n" + file.text].join("\n");
		var built = {files: held, digest: digest};
		caches.generatedFiles.set(key, built);
		return built;
	}

	/** The `.hx` files under `root`, sorted, each by its path there. */
	public static function filesUnder(root:String, within:String = ""):Array<{path:String, text:String}> {
		var result:Array<{path:String, text:String}> = [];
		if (!HostFiles.exists(root) || !HostFiles.isDirectory(root))
			return result;
		var entries = HostFiles.readDirectory(root);
		std.Comparison.sort(entries);
		for (entry in entries) {
			var path = Paths.join([root, entry]);
			if (HostFiles.isDirectory(path)) {
				for (file in filesUnder(path, within + entry + "/"))
					result.push(file);
			} else if (entry.endsWith(".hx"))
				result.push({path: within + entry, text: HostFiles.readText(path)});
		}
		return result;
	}

	/** The member's FFI interfaces by name; null when they are not whole, which its own compiler reports. */
	static function interfacesIn(member:LintMember, caches:GroupCaches):Null<Map<String, LintInterface>> {
		var projections:Map<String, {path:String, text:String}> = [],
			result:Map<String, LintInterface> = [],
			needed:Array<String> = [];
		for (path => text in member.projections) {
			var key = path + "\n" + text;
			var name:Null<String>;
			if (caches.parsedProjections.exists(key))
				name = caches.parsedProjections.get(key);
			else {
				name = HxiProjectionProfile.parse(path, text).interfaceName;
				caches.parsedProjections.set(key, name);
			}
			if (name == null || projections.exists(name))
				return null;
			projections.set(name, {path: path, text: text});
		}
		for (path => text in member.interfaces) {
			var key = path + "\n" + text;
			var parsed = caches.parsedInterfaces.get(key);
			if (parsed == null) {
				var model = HxiParser.parse(path, text);
				parsed = {name: model.name, dependencies: model.dependencies};
				caches.parsedInterfaces.set(key, parsed);
			}
			var projection = projections.get(parsed.name);
			if (result.exists(parsed.name))
				return null;
			result.set(parsed.name, {
				identity: text + "\n--projection--\n" + (projection == null ? "" : projection.text),
				path: path,
				projectionPath: projection == null ? null : projection.path
			});
			for (dependency in parsed.dependencies)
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

	/** The compiler the group last typed with. */
	var typing:Null<CompilerBase> = null;

	/** Takes the compiler back from `warm`: what stopped its analysis was no error in a source, so its state may be half made. */
	public function abandon(warm:LintCompilers):Void {
		var failed = typing;
		if (failed != null)
			warm.discard(failed);
	}

	/** How many times the group leaves out the members with an error and types the others, before it gives up. */
	static inline final ATTEMPTS = 8;

	/**
	 * The compiler that holds the sources of every member, with the options they share: the one `warm` keeps for these members, if
	 * any.
	 */
	function sharedCompiler(stdlib:String, ?warm:LintCompilers):{compiler:CompilerBase, options:SharedOptions} {
		var generatedRoots = [for (root in standIns) root],
			options = SharedOptions.merge([for (member in members) member.options], generatedRoots);
		function make():CompilerBase
			return makeCompiler(stdlib, options, generatedRoots);
		var compiler = warm == null ? make() : warm.take("group\n"
			+ [for (member in members) member.key(stdlib)].join("\n"), members[0].readFile, make);
		typing = compiler;
		addSources(compiler);
		return {compiler: compiler, options: options};
	}

	function makeCompiler(stdlib:String, options:SharedOptions, generatedRoots:Array<String>):CompilerBase {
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
		var compiler = new CompilerBase(stdlib, compiler.compilation.AllBackendsRegistry.instance, null,
			LintMember.configuration(texts, profiles));
		compiler.configure("workspace", "workspace", members[0].defines);
		compiler.options = options.options;
		addRoots(compiler, generatedRoots);
		return compiler;
	}

	function addSources(compiler:CompilerBase):Void {
		// Keep `packageCode = false` whenever any member in the group owns the module as a root source.
		var moduleDependency:Map<String, Bool> = [],
			sourceByModule:Map<String, LintSource> = [],
			moduleOrder:Array<String> = [];
		for (member in members)
			for (source in member.sources) {
				var known = moduleDependency.get(source.module);
				if (known == null) {
					moduleOrder.push(source.module);
					sourceByModule.set(source.module, source);
				}
				moduleDependency.set(source.module, source.dependency && known != false);
			}
		for (mod in moduleOrder) {
			var source = sourceByModule.get(mod);
			if (source != null)
				compiler.update(source.relPath, source.source, source.module, source.path,
					moduleDependency.get(mod) == true);
		}
	}

	/**
	 * The members whose own analysis would find nothing and fail on nothing. Every member's modules are typed at once: a member
	 * is clean when its part of that program is the program it has alone (`isOwn`), and no finding `findings` gives is in it.
	 */
	public function clean(stdlib:String, findings:(CompilerBase, AnalysisResult) -> Array<String>,
			?warm:LintCompilers):Array<LintMember> {
		var built = sharedCompiler(stdlib, warm),
			compiler = built.compiler,
			options = built.options;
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
				var failed:Array<Int> = [],
					sound = soundIn(typed, error, failed);
				for (index in failed)
					reporting.push(members[index]);
				if (sound.length == typed.length)
					break;
				leaveOut(compiler, typed, sound);
				typed = sound;
			}
		}
		var analysis = result, proven:Array<LintMember> = [];
		if (analysis != null) {
			var implied = analysis.impliedModules ?? [],
				found:Map<String, Bool> = [for (path in findings(compiler, analysis)) path => true],
				holders:Map<String, Array<compiler.modules.ModuleSourceLoader.HeldModule>> = [];
			for (index in typed) {
				var program = compiler.programOf(members[index].modules, implied);
				if (anyFound(compiler, program, found))
					reporting.push(members[index]);
				else if (isOwn(index, compiler, options, program, holders))
					proven.push(members[index]);
			}
		}
		if (warm != null)
			warm.release(compiler);
		else {
			compiler.retireSources();
			compiler.close();
		}
		return proven;
	}

	/**
	 * Types all members in this group once with `readsBodies: true` and runs isolated per-member `unreachable` analysis
	 * via a shared `TypedReachabilityIndex`. Returns the specs whose program matched standalone semantics (`isOwn` and,
	 * for executables, valid entry point); any remaining specs fall back to standalone analysis. With `warm`, the answer it kept
	 * of the same members is given while nothing they read changed, and this one is kept.
	 */
	public function analyzeUnreachable(stdlib:String, specByMember:runtime.ObjectMap<LintMember, UnreachableMemberSpec>,
			onResult:(UnreachableMemberSpec, UnreachableAnalysis) -> Void,
			?warm:LintCompilers):Array<UnreachableMemberSpec> {
		var specs = [for (member in members) specByMember.get(member)],
			key = warm == null ? "" : "unreachable group\n" + [for (index in 0...members.length) {
				var spec = specs[index];
				spec == null ? "" : members[index].reachabilityKey(stdlib, spec.entryModule, spec.roots,
					spec.recordCandidates);
			}].join("\n"),
				known = warm == null ? null : warm.recall(key, members[0].readFile),
				answer = known ?? typeReachability(stdlib, specs, warm, key);
		for (index in answer.failed)
			reporting.push(members[index]);
		var answered:Array<UnreachableMemberSpec> = [];
		for (index in 0...members.length) {
			var spec = specs[index], found = answer.found[index];
			if (spec != null && found != null) {
				onResult(spec, found);
				answered.push(spec);
			}
		}
		return answered;
	}

	/** The answer of `analyzeUnreachable`, typed with a new compiler, which `warm` keeps for `key`. */
	function typeReachability(stdlib:String, specs:Array<Null<UnreachableMemberSpec>>, warm:Null<LintCompilers>,
			key:String):ReachabilityAnswer {
		var built = sharedCompiler(stdlib),
			compiler = built.compiler,
			options = built.options,
			found:Array<Null<UnreachableAnalysis>> = [for (_ in members) null],
			failed:Array<Int> = [];
		var typed = [for (index in 0...members.length) if (specs[index] != null) index],
			result:Null<AnalysisResult> = null;
		for (_ in 0...ATTEMPTS) {
			if (typed.length < 2)
				break;
			var modules:Array<String> = [], modSeen:Map<String, Bool> = [];
			for (index in typed) {
				var spec = specs[index];
				if (spec == null)
					continue;
				for (module in spec.roots)
					if (!modSeen.exists(module)) {
						modSeen.set(module, true);
						modules.push(module);
					}
			}
			if (modules.length == 0)
				break;
			try {
				result = compiler.analyze(ModuleReachability.NO_ENTRY, null, {
					requireEntry: false,
					roots: modules,
					repairsSyntax: true,
					indexSemantics: false,
					readsBodies: true
				});
				break;
			} catch (error:CompileError) {
				var sound = soundIn(typed, error, failed);
				if (sound.length == typed.length)
					break;
				leaveOut(compiler, typed, sound, specs);
				typed = sound;
			}
		}
		var analysis = result;
		if (analysis != null) {
			var reachIndex = UnreachableFunctions.indexTyped(compiler, analysis);
			if (reachIndex != null) {
				var implied = analysis.impliedModules ?? [],
					holders:Map<String, Array<compiler.modules.ModuleSourceLoader.HeldModule>> = [];
				for (index in typed) {
					var spec = specs[index];
					if (spec == null || spec.roots.length == 0)
						continue;
					var entryModule = spec.entryModule;
					if (entryModule != null && !reachIndex.hasValidExecutableEntry(entryModule))
						continue;
					var program = compiler.programOf(spec.roots, implied);
					if (!isOwn(index, compiler, options, program, holders))
						continue;
					if (entryModule == null) {
						var libModuleMap:Map<String, Bool> = [for (name in spec.roots) name => true];
						found[index] = reachIndex.findInProgram(program, spec.recordCandidates ? spec.roots : [],
							libModuleMap, null, null, true);
					} else {
						var exported = [for (point in LiveEntryPoints.ALL) entryModule + "." + point];
						var ownInGraph = spec.recordCandidates ? ownModulesOf(index, compiler, program) : [];
						found[index] = reachIndex.findInProgram(program, ownInGraph, null, entryModule, exported, true);
					}
				}
			}
		}
		var answer:ReachabilityAnswer = {found: found, failed: failed};
		if (warm != null) {
			var texts:Map<String, String> = [];
			for (member in members)
				member.addTexts(texts);
			warm.remember(key, answer, compiler, texts);
		}
		compiler.retireSources();
		compiler.close();
		return answer;
	}

	/**
	 * The modules in `program` that would be non-`packageCode`, non-stdlib modules in `members[index]`'s own compiler.
	 */
	function ownModulesOf(index:Int, compiler:CompilerBase, program:Array<String>):Array<String> {
		var member = members[index],
			ownSources:Map<String, Bool> = [for (s in member.sources) if (!s.dependency) s.module => true],
			projected:Map<String, Bool> = [],
			ownDirs:Array<String> = [];
		for (name in interfacesOf[index].keys())
			for (file in compiler.ffi.projectedFiles(name))
				projected.set(ModulePath.fromFile(file), true);
		for (root in member.roots)
			if (root.packageName == null && !root.dependency)
				ownDirs.push(Paths.addTrailingSlash(LintMember.canonicalPath(root.path)));
		for (root in member.generatedRoots)
			ownDirs.push(Paths.addTrailingSlash(LintMember.canonicalPath(canonical.get(root) ?? root)));
		var result:Array<String> = [];
		for (name in program) {
			var state = compiler.modules.get(name);
			if (state == null || state.source.isStandardLibrarySource)
				continue;
			if (ownSources.exists(name)) {
				result.push(name);
				continue;
			}
			var file = state.source.physicalPath;
			if (projected.exists(name) && !Paths.isAbsolute(file))
				continue;
			var canon = LintMember.canonicalPath(file);
			for (dir in ownDirs)
				if (canon.startsWith(dir)) {
					result.push(name);
					break;
				}
		}
		return result;
	}

	/** Adds every member's roots: as a dependency's only where each member that has the root has it as one, which types least of it. */
	function addRoots(compiler:CompilerBase, generatedRoots:Array<String>):Void {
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
			if (HostFiles.exists(root) && HostFiles.isDirectory(root))
				compiler.addSourceRoot(root);
		for (root in order) {
			var packageName = root.packageName;
			if (packageName != null)
				compiler.addPackageSourceRoot(packageName, root.path, dependency.get(key(root)) == true);
		}
	}

	/**
	 * The members of `typed` that may type without the ones `error` is about: those that lint a file it is in or, when none does,
	 * those with such a file under a root. An error in no file is about every member. Those that lint such a file go to `failed`.
	 */
	function soundIn(typed:Array<Int>, error:CompileError, failed:Array<Int>):Array<Int> {
		var paths:Array<String> = [];
		for (diagnostic in error.diagnostics) {
			var path = LintMember.canonicalPath(diagnostic.span.file.physicalPath);
			if (!HostFiles.exists(path))
				return [];
			paths.push(path);
		}
		var sound:Array<Int> = [];
		for (index in typed)
			if (lints(members[index], paths))
				failed.push(index);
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
			var directory = Paths.addTrailingSlash(LintMember.canonicalPath(root.path));
			for (path in paths)
				if (path.startsWith(directory))
					return true;
		}
		return false;
	}

	/** Takes the sources only members of `typed` outside `sound` lint out of `compiler`: one may be a file others read by another name. */
	function leaveOut(compiler:CompilerBase, typed:Array<Int>, sound:Array<Int>,
			?specs:Array<Null<UnreachableMemberSpec>>):Void {
		var kept:Map<String, Bool> = [];
		for (index in sound) {
			for (module in members[index].modules)
				kept.set(module, true);
			if (specs != null) {
				var spec = specs[index];
				if (spec != null)
					for (module in spec.roots)
						kept.set(module, true);
			}
		}
		for (index in typed)
			if (sound.indexOf(index) < 0) {
				for (module in members[index].modules)
					if (!kept.exists(module))
						compiler.removeModule(module);
				if (specs != null) {
					var spec = specs[index];
					if (spec != null)
						for (module in spec.roots)
							if (!kept.exists(module))
								compiler.removeModule(module);
				}
			}
	}

	static function anyFound(compiler:CompilerBase, program:Array<String>, found:Map<String, Bool>):Bool {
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
	function isOwn(index:Int, compiler:CompilerBase, options:SharedOptions, program:Array<String>,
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
			} else if (projected.exists(name) && !Paths.isAbsolute(file)) {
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
						ownFile = root + holder.path.removePrefix(holder.root);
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

	/** Forgets the files earlier runs of this process read (`LintCompilers.begin`). */
	public static function forgetFiles():Void {
		LintMember.forgetListed();
		NameUses.forget();
	}

	/**
	 * The members of `members` proven clean; `findings` gives the linted files the rule finds something in. The compilers that type
	 * them are left to `warm`, if given, for the next lint.
	 */
	public static function clean(members:Array<LintMember>, stdlib:String,
			findings:(CompilerBase, AnalysisResult) -> Array<String>, ?warm:LintCompilers):Array<LintMember> {
		var proven:Array<LintMember> = [],
			pending = [for (member in members) if (member.modules.length > 0) member],
			tried = 0,
			caches = new GroupCaches();
		for (_ in 0...ROUNDS) {
			var known = proven.length, reporting:Array<LintMember> = [];
			for (group in groupsOf(pending, caches)) {
				if (group.members.length < 2)
					continue;
				try {
					for (member in group.clean(stdlib, findings, warm))
						proven.push(member);
				} catch (_:Exception) {
					// Two members' files under one name, say: each member's own compiler decides.
					if (warm != null)
						group.abandon(warm);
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

	/**
	 * Types compatible workspace members together for `unreachable` lint and delivers isolated per-member reachability
	 * results to `onResult`. Returns the `spec.index` values answered by shared typing; any remaining members must be
	 * analyzed standalone. The answers are left to `warm`, if given, for the next lint.
	 */
	public static function analyzeUnreachable(specs:Array<UnreachableMemberSpec>, stdlib:String,
			onResult:(UnreachableMemberSpec, UnreachableAnalysis) -> Void, ?warm:LintCompilers):Array<Int> {
		var answered:Array<Int> = [],
			answeredSet:Map<Int, Bool> = [],
			pending = [for (spec in specs) if (spec.roots.length > 0) spec],
			caches = new GroupCaches();
		for (_ in 0...ROUNDS) {
			if (pending.length < 2)
				break;
			var known = answered.length,
				specByMember = new runtime.ObjectMap<LintMember, UnreachableMemberSpec>(),
				members:Array<LintMember> = [],
				failedMembers = new runtime.ObjectMap<LintMember, Bool>();
			for (spec in pending) {
				specByMember.set(spec.member, spec);
				members.push(spec.member);
			}
			for (group in groupsOf(members, caches)) {
				if (group.members.length < 2)
					continue;
				try {
					for (spec in group.analyzeUnreachable(stdlib, specByMember, onResult, warm))
						if (!answeredSet.exists(spec.index)) {
							answeredSet.set(spec.index, true);
							answered.push(spec.index);
						}
				} catch (_:Exception) {
					// Fall back to standalone for this group's members.
				}
				for (member in group.reporting)
					failedMembers.set(member, true);
			}
			if (answered.length == known)
				break;
			pending = [
				for (spec in pending)
					if (!answeredSet.exists(spec.index) && !failedMembers.exists(spec.member)) spec
			];
		}
		return answered;
	}

	/** `members` in groups one compiler can hold; without those whose inputs do not parse, which their own compiler reports. */
	static function groupsOf(members:Array<LintMember>, caches:GroupCaches):Array<LintGroup> {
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
					var group = new LintGroup(caches);
					if (group.accept(member))
						groups.push({profile: profile, group: group});
				}
			} catch (_:Exception) {
				// An FFI interface that does not parse, say.
			}
		}
		return [for (entry in groups) entry.group];
	}
}
