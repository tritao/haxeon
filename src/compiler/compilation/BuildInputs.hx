package compiler.compilation;

import compiler.core.Source.SourceFile;
import compiler.query.Digest;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind;
import compiler.query.QueryStore.QueryKeyIdentity;
import std.text.Format;

/**
 * What a session's builds are made from, as inputs of its query database (`docs/design/QUERY_ENGINE.md`, Model): each module's
 * source, the embedded texts its parse read, the compile options that change output, the target profile, and the rest of the
 * configuration a build reads (defines, source roots, exported functions, FFI interfaces). An input set to an equal value starts
 * no revision, so the database's input revision is what a result reused whole is current with (`Compiler.compile`).
 */
class BuildInputs {
	public final database:QueryDatabase;

	/** By module id: the module's source file (path, physical path, standard-library flag and text). */
	public final sources:QueryKind<SourceFile>;

	/** By module id: the digests of the embedded texts the module's parse read, as their files hold them now. */
	public final embedded:QueryKind<String>;

	/** The compile options that change output (`CompileOptions.key`). */
	public final options:QueryKind<String>;

	/** The target profile the IR is made for (`TargetProfile.key`). */
	public final target:QueryKind<compiler.ir.pipeline.TargetProfile>;

	/** The defines and their scope, as the request names them (`Compiler.configure`). */
	public final configuration:QueryKind<String>;

	/** The source roots modules are loaded from, in the order they were added. */
	public final sourceRoots:QueryKind<String>;

	/** The functions the host calls, sorted. */
	public final exports:QueryKind<String>;

	/** The FFI interfaces and projections registered, in order, by path and text. */
	public final ffi:QueryKind<String>;

	final moduleIds:Map<String, Int> = [];
	final moduleNames:Array<String> = [];
	final roots:Array<String> = [];
	final ffiSources:Array<String> = [];
	var listsChanged = false;

	public function new(database:QueryDatabase) {
		this.database = database;
		// A store keeps each input's digest (ADR 0025 decision 4, a fingerprint): a restarted session that sets an input to what the
		// store's session had starts no revision, so what read it holds.
		var moduleIds = this.moduleIds, moduleNames = this.moduleNames;
		var nameOf = (id:Int) -> moduleNames[id];
		var idOf = (name:String) -> internModuleId(moduleIds, moduleNames, name);
		var byModule = QueryKeyIdentity.byName(nameOf, idOf), single = QueryKeyIdentity.byName(_ -> "", _ -> 0);
		sources = database.register(QueryKind.input("source", digestSource, sameSource,
			nameOf).persistAs(byModule), Decides);
		embedded = database.register(QueryKind.input("embedded", digestString, sameString,
			nameOf).persistAs(byModule), Decides);
		options = database.register(QueryKind.input("options", digestString, sameString).persistAs(single), Decides);
		target = database.register(QueryKind.input("target", digestProfile, sameProfile).persistAs(single), Decides);
		configuration = database.register(QueryKind.input("configuration", digestString, sameString).persistAs(single),
			Decides);
		sourceRoots = database.register(QueryKind.input("source-roots", digestString, sameString).persistAs(single),
			Decides);
		exports = database.register(QueryKind.input("exports", digestString, sameString).persistAs(single), Decides);
		ffi = database.register(QueryKind.input("ffi", digestString, sameString).persistAs(single), Decides);
	}

	/** The id of module `name`, interned the first time it is named. */
	public function moduleId(name:String):Int
		return internModuleId(moduleIds, moduleNames, name);

	static function internModuleId(moduleIds:Map<String, Int>, moduleNames:Array<String>, name:String):Int {
		var known = moduleIds.get(name);
		if (known != null)
			return known;
		var made = moduleNames.length;
		moduleIds.set(name, made);
		moduleNames.push(name);
		return made;
	}

	public function setSource(module:String, file:SourceFile):Void
		database.set(sources, moduleId(module), file);

	/** Module `module` left the program, with what its parse read. */
	public function removeSource(module:String):Void {
		var id = moduleId(module);
		database.remove(sources, id);
		database.remove(embedded, id);
	}

	public function setEmbedded(module:String, digests:String):Void
		database.set(embedded, moduleId(module), digests);

	/** The options, target and configuration given since the last build started, which the next sets (`settle`). */
	var nextOptions:Null<String> = null;

	var nextTarget:Null<compiler.ir.pipeline.TargetProfile> = null;
	var nextConfiguration:Null<String> = null;
	var nextExports:Null<String> = null;

	public function setOptions(key:String):Void
		nextOptions = key;

	public function setTarget(profile:compiler.ir.pipeline.TargetProfile):Void
		nextTarget = profile;

	public function setConfiguration(identity:String, scopeIdentity:String):Void
		nextConfiguration = identity + "\n" + scopeIdentity;

	/** A source root, given as its kind and path: one added again is a change, as the loader looks in it again. */
	public function addSourceRoot(root:String):Void {
		roots.push(root);
		listsChanged = true;
	}

	public function setExports(sorted:Array<String>):Void
		nextExports = sorted.join("\n");

	public function addFfiSource(kind:String, path:String, text:String):Void {
		var digest = new Digest().string(text);
		ffiSources.push(kind + ":" + path + ":" + Format.hex(digest.first, 8).toUpperCase() + Format.hex(digest.second,
			8).toUpperCase());
		listsChanged = true;
	}

	/**
	 * Sets the session-wide inputs as they now are, as a build starts: the last options, target, configuration and exports
	 * given, and the lists given a part at a time (source roots, FFI sources). Only a build reads them, so a session that gives
	 * them in another order, or gives a default first, starts no revision for a value the build reads as it was.
	 */
	public function settle():Void {
		var options = nextOptions, target = nextTarget, configuration = nextConfiguration, exports = nextExports;
		nextOptions = null;
		nextConfiguration = null;
		nextExports = null;
		nextTarget = null;
		if (options != null)
			database.set(this.options, 0, options);
		if (target != null)
			database.set(this.target, 0, target);
		if (configuration != null)
			database.set(this.configuration, 0, configuration);
		if (exports != null)
			database.set(this.exports, 0, exports);
		if (!listsChanged)
			return;
		listsChanged = false;
		database.set(sourceRoots, 0, roots.join("\n"));
		database.set(ffi, 0, ffiSources.join("\n"));
	}

	/** The name of the module whose id is `id` (`moduleId`). */
	public function moduleName(id:Int):String
		return moduleNames[id];

	static function digestSource(file:SourceFile, digest:Digest):Void
		digest.string(file.path)
			.string(file.physicalPath)
			.bool(file.isStandardLibrarySource)
			.int(file.bytes.length)
			.digest(file.contentHash(), file.secondContentHash());

	static function sameSource(left:SourceFile, right:SourceFile):Bool
		return left.path == right.path && left.physicalPath == right.physicalPath
			&& left.isStandardLibrarySource == right.isStandardLibrarySource && left.text == right.text;

	static function digestString(value:String, digest:Digest):Void
		digest.string(value);

	static function sameString(left:String, right:String):Bool
		return left == right;

	static function digestProfile(profile:compiler.ir.pipeline.TargetProfile, digest:Digest):Void
		digest.string(profile.key());

	static function sameProfile(left:compiler.ir.pipeline.TargetProfile, right:compiler.ir.pipeline.TargetProfile):Bool
		return left.key() == right.key();
}
