package compiler.modules;

import compiler.core.Diagnostic;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.syntax.Ast.AstFieldAccess;
import compiler.types.CompilerTypeCodec.CompilerTypeReader;
import compiler.types.CompilerTypeCodec.CompilerTypeWriter;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedReaches;

/**
 * Writes what a module's typing made of it for a query store (`StoredModules`): the headers of its typed functions as a released
 * function has them (`TypedFunction.releasedReaches`, no body), their spans and warnings, and the types they name. A span names its
 * file by path, written once per record with the file's hashes, so the reader can tell whether the file it would place the span in
 * is the one the record was made from. A span in an earlier text of a file the session holds (a generated class a live session
 * carried since that text, `ProgramTyper.takeFromPrevious`) is written in the file's current text (`current`), its range cut to
 * it: no output reads where such a class was first made, which a fresh build places elsewhere.
 */
class ModuleRecordWriter {
	public final output:QueryStoreWriter;
	public final types:CompilerTypeWriter;

	final files:Map<String, Int> = [];
	var fileCount = 0;
	final current:(String) -> Null<SourceFile>;

	public function new(output:QueryStoreWriter, @:escaping current:(String) -> Null<SourceFile>) {
		this.output = output;
		this.current = current;
		types = new CompilerTypeWriter(output);
	}

	public function span(value:SourceSpan):Void {
		var reason = value.generatedReason;
		if (reason != null && value.file.path.startsWith(GENERATED_FILE)) {
			output.scalar(SpanTag.GENERATED);
			output.text(reason);
			return;
		}
		output.scalar(reason != null ? SpanTag.GENERATED_IN : SpanTag.PLAIN);
		file(value.file.origin);
		output.count(value.start);
		output.count(value.end);
		if (reason != null)
			output.text(reason);
	}

	function file(value:SourceFile):Void {
		var known = files.get(value.path);
		if (known != null) {
			output.scalar(known);
			return;
		}
		var index = fileCount++, held = current(value.path) ?? value;
		files.set(value.path, index);
		output.scalar(-1);
		output.text(held.path);
		output.scalar(held.contentHash());
		output.scalar(held.secondContentHash());
		output.count(held.byteLength);
	}

	public function diagnostics(values:Null<Array<Diagnostic>>):Void {
		if (values == null) {
			output.flag(false);
			return;
		}
		output.flag(true);
		output.count(values.length);
		for (value in values) {
			output.text(value.code);
			output.text(value.message);
			output.flag(value.severity == Warning);
			span(value.span);
			output.count(value.fixes.length);
			for (fix in value.fixes) {
				output.text(fix.id);
				output.text(fix.title);
				output.count(fix.edits.length);
				for (edit in fix.edits) {
					span(edit.span);
					output.text(edit.replacement);
				}
			}
			var unresolved = value.unresolvedName;
			output.flag(unresolved != null);
			if (unresolved != null) {
				output.text(cast unresolved.kind);
				output.text(unresolved.name);
			}
			texts(value.notes);
			texts(value.importCandidates);
		}
	}

	public function texts(values:std.collections.ReadonlyArray<String>):Void {
		output.count(values.length);
		for (value in values)
			output.text(value);
	}

	public function optionalText(value:Null<String>):Void {
		output.flag(value != null);
		if (value != null)
			output.text(value);
	}

	function optionalFlag(value:Null<Bool>):Void
		output.scalar(value == null ? 2 : value ? 1 : 0);

	function inlineRequest(value:Null<compiler.types.TypedAst.InlineRequest>):Void
		output.scalar(value == compiler.types.TypedAst.InlineRequest.Inline
			? 1 : value == compiler.types.TypedAst.InlineRequest.Never ? 2 : 0);

	function textMap(values:Map<String, String>):Void {
		var keys = [for (key in values.keys()) key];
		std.Comparison.sort(keys);
		output.count(keys.length);
		for (key in keys) {
			output.text(key);
			output.text(values.get(key) ?? "");
		}
	}

	/**
	 * A function's cells, each by its local: the receiver, an argument by its place, or a local of the body by its names, which a
	 * released function no longer has, so only the objects the cells name are read of it (`FrontendCompilation.objectsMadeBy`).
	 */
	function cells(fn:TypedFunction):Void {
		var locals = [for (local in fn.cells.keys()) local];
		locals.sort((left, right) -> left.text == right.text
			? std.Comparison.compare(left.sourceName ?? "", right.sourceName ?? "")
			: std.Comparison.compare(left.text, right.text));
		output.count(locals.length);
		for (local in locals) {
			var argument = -1;
			for (index in 0...fn.arguments.length)
				if (fn.arguments[index].local == local) {
					argument = index;
					break;
				}
			if (local == TypedLocal.RECEIVER)
				output.scalar(0);
			else if (argument >= 0) {
				output.scalar(1);
				output.count(argument);
			} else {
				output.scalar(2);
				output.text(local.text);
				optionalText(local.sourceName);
			}
			output.text(fn.cells.get(local) ?? "");
		}
	}

	/**
	 * A specialization's span as its declaration's place and text alone, for it can outlive an edit elsewhere in its module: a reader
	 * requires that declaration at that place, and not the whole file as it was. A session keeps a specialization across such an
	 * edit too, with its span in the earlier text, whose bytes it has released (`Compiler.retireSupersededSources`): as `span` does,
	 * this writes it in the file's current text, where the declaration is found by its anchor. False, writing nothing, when it is
	 * not found there, or no text of it is held.
	 */
	function declaration(value:SourceSpan):Bool {
		var length = value.end - value.start;
		if (value.generatedReason != null || length <= 0)
			return false;
		var typed = value.file.origin,
			held = current(typed.path) ?? typed,
			start = held == typed ? value.start : typed.declarationStartIn(held, value.start, value.end);
		if (start < 0 || start + length > held.bytes.length)
			return false;
		output.scalar(SpanTag.DECLARATION);
		output.text(held.path);
		output.count(start);
		output.count(start + length);
		output.count(held.lineAt(start));
		output.text(SourceFile.hashBytes(held.bytes.sub(start, length)));
		return true;
	}

	/** A typed function's header, as a released function keeps it: what its body reached in place of its body. */
	public function header(fn:TypedFunction):Void {
		output.text(fn.name);
		switch fn.role {
			case UserFunction:
				output.scalar(0);
			case GenericFunction:
				output.scalar(1);
			case LambdaFunction:
				output.scalar(2);
			case IterationFunction:
				output.scalar(3);
			case OtherFunction:
				output.scalar(4);
			case DefaultArgumentsFunction:
				output.scalar(5);
			case ProviderFunction(subject, operation):
				output.scalar(6);
				types.type(subject);
				output.text(operation);
		}
		optionalText(fn.origin);
		optionalText(fn.originKind == null ? null : cast fn.originKind);
		var typeArguments = fn.typeArguments;
		output.flag(typeArguments != null);
		if (typeArguments != null)
			types.types(typeArguments);
		optionalText(fn.owner);
		optionalText(fn.physicalOwner);
		output.flag(fn.isStatic);
		output.flag(fn.isConstructor);
		inlineRequest(fn.isInline);
		optionalFlag(fn.isKept);
		optionalFlag(fn.isExposed);
		optionalFlag(fn.isNullSafe);
		optionalFlag(fn.isNoGc);
		output.count(fn.arguments.length);
		for (argument in fn.arguments) {
			output.text(argument.local.text);
			optionalText(argument.local.sourceName);
			types.type(argument.type);
			optionalFlag(argument.filledByCallee);
		}
		types.type(fn.result);
		optionalText(fn.dispatchEntry);
		cells(fn);
		textMap(fn.cellCaptures);
		if (fn.role != GenericFunction || !declaration(fn.span))
			span(fn.span);
		diagnostics(fn.warnings);
		var reaches = fn.releasedReaches ?? TypedReaches.ofFunction(fn);
		texts(reaches.values);
		output.count(reaches.createdStart);
	}

	/**
	 * A class no source declares, as retention takes it from the last build (`ProgramTyper.takeFromPrevious`): a specialization by
	 * what it specializes, which the typer asks for again, and a generated class (a key path cache, an enum's interface adapter)
	 * whole, its methods as headers. False, writing nothing, for one this codec cannot write: a store then restores no module.
	 */
	public static function storable(entry:TypedClass):Bool {
		if (entry.specializationOrigin != null)
			return entry.specializationArguments != null;
		if (entry.nativeLayouts.length > 0)
			return false;
		for (field in entry.fields)
			if (field.inlineValue != null || field.metadata.length > 0 || field.warnings != null
				|| (field.initializer != null && !nilInitializer(field)))
				return false;
		return true;
	}

	static function nilInitializer(field:TypedField):Bool {
		var initializer = field.initializer;
		return initializer != null && compiler.types.typing.keypaths.KeyPathRuntime.isNil(initializer);
	}

	public function generatedClass(entry:TypedClass):Void {
		output.text(entry.name);
		var origin = entry.specializationOrigin, arguments = entry.specializationArguments;
		output.flag(origin != null);
		if (origin != null && arguments != null) {
			output.text(origin);
			types.types(arguments);
			return;
		}
		var parameters = entry.genericParameters;
		output.flag(parameters != null);
		if (parameters != null)
			texts(parameters);
		output.flag(entry.isValue);
		output.flag(entry.isFlat);
		output.flag(entry.isPortable);
		output.flag(entry.isNativeValue);
		output.flag(entry.isNullSafe == true);
		optionalText(entry.base);
		texts(entry.interfaces);
		output.count(entry.fields.length);
		for (field in entry.fields) {
			output.text(field.name);
			types.type(field.type);
			output.flag(field.initializer != null);
			optionalFlag(field.isDynamicMethod);
			access(field.readAccess);
			access(field.writeAccess);
			output.flag(field.isStatic);
			output.flag(field.isInline);
			output.flag(field.isFinal);
			output.flag(field.nullSafetyOff);
			span(field.span);
		}
		output.count(entry.methods.length);
		for (method in entry.methods)
			header(method);
		span(entry.span);
	}

	function access(value:Null<compiler.syntax.Ast.AstFieldAccess>):Void
		output.scalar(value == null ? -1 : switch value {
			case DefaultAccess: 0;
			case NullAccess: 1;
			case NeverAccess: 2;
			case GetAccess: 3;
			case SetAccess: 4;
			case DynamicAccess: 5;
		});

	public static inline final GENERATED_FILE = "<generated:";
}

/** Thrown while reading a record that names a file this process does not hold as the record saw it: the record is not taken. */
class StaleRecord extends Exception {}

/** Reads what `ModuleRecordWriter` wrote, placing spans in the files `files` gives by path. */
class ModuleRecordReader {
	public final input:QueryStoreReader;
	public final types:CompilerTypeReader;

	final files:Array<SourceFile> = [];
	final fileOf:(String) -> Null<SourceFile>;

	var previousDeclarations = false;
	public var sourcesMatch(default, null) = true;

	/**
	 * Only the previous build's generated declarations may outlive edits to their source.
	 * Module units, diagnostics and per-module declarations still require an exact file.
	 */
	@:allow(compiler.modules.StoredModules)
	static function forPreviousDeclarations(input:QueryStoreReader,
			@:escaping fileOf:(String) -> Null<SourceFile>):ModuleRecordReader {
		var reader = new ModuleRecordReader(input, fileOf);
		reader.previousDeclarations = true;
		return reader;
	}

	public function new(input:QueryStoreReader, @:escaping fileOf:(String) -> Null<SourceFile>) {
		this.input = input;
		this.fileOf = fileOf;
		types = new CompilerTypeReader(input);
	}

	public function span():SourceSpan {
		var tag = input.scalar();
		if (tag == SpanTag.GENERATED)
			return SourceSpan.generated(input.text());
		if (tag == SpanTag.DECLARATION) {
			var path = input.text(),
				start = input.count(),
				end = input.count(),
				line = input.count(),
				hash = input.text(),
				found = fileOf(path);
			if (found == null || end <= start || end > found.bytes.length || found.lineAt(start) != line
				|| SourceFile.hashBytes(found.bytes.sub(start, end - start)) != hash)
				throw new StaleRecord(path);
			return new SourceSpan(found, start, end);
		}
		var file = file(), length = file.bytes.length, start = input.count(), end = input.count();
		if (end > length)
			end = length;
		if (start > end)
			start = end;
		return switch tag {
			case SpanTag.PLAIN: new SourceSpan(file, start, end);
			case SpanTag.GENERATED_IN: SourceSpan.generatedIn(file, start, end, input.text());
			case _: throw new compiler.core.InternalError("invalid span in a module record");
		};
	}

	function file():SourceFile {
		var index = input.scalar();
		if (index >= 0) {
			if (index >= files.length)
				throw new compiler.core.InternalError("invalid file in a module record");
			return files[index];
		}
		var path = input.text(),
			hash = input.scalar(),
			second = input.scalar(),
			length = input.count(),
			found = fileOf(path);
		if (found == null)
			throw new StaleRecord(path);
		if (found.contentHash() != hash || found.secondContentHash() != second || found.bytes.length != length) {
			if (!previousDeclarations)
				throw new StaleRecord(path);
			// As for a generated declaration carried by a live session, span() bounds its
			// previous range to the current file. It cannot certify current declarations.
			sourcesMatch = false;
		}
		files.push(found);
		return found;
	}

	public function diagnostics():Null<Array<Diagnostic>> {
		if (!input.flag())
			return null;
		return [for (_ in 0...input.count()) {
			var code:compiler.core.DiagnosticCode = cast input.text(),
				message = input.text(),
				severity = input.flag() ? compiler.core.Diagnostic.DiagnosticSeverity.Warning
					: compiler.core.Diagnostic.DiagnosticSeverity.Error,
				at = span();
			var fixes:Array<compiler.core.Diagnostic.DiagnosticFix> = [for (_ in 0...input.count()) {
				var id = input.text(), title = input.text();
				{id: id,
					title: title,
					edits: [for (_ in 0...input.count()) {
						var editSpan = span();
						{
							span: editSpan, replacement: input.text()
						};
					}]};
			}];
			var unresolved:Null<compiler.core.Diagnostic.UnresolvedName> = null;
			if (input.flag()) {
				var kind:compiler.core.UnresolvedNameKind = cast input.text();
				unresolved = {kind: kind, name: input.text()};
			}
			var diagnostic = new Diagnostic(code, message, at, severity, fixes, unresolved);
			for (note in texts())
				diagnostic.notes.push(note);
			for (candidate in texts())
				diagnostic.importCandidates.push(candidate);
			diagnostic;
		}];
	}

	public function texts():Array<String>
		return [for (_ in 0...input.count()) input.text()];

	public function optionalText():Null<String>
		return input.flag() ? input.text() : null;

	function inlineRequest():compiler.types.TypedAst.InlineRequest
		return switch input.scalar() {
			case 1: compiler.types.TypedAst.InlineRequest.Inline;
			case 2: compiler.types.TypedAst.InlineRequest.Never;
			case _: compiler.types.TypedAst.InlineRequest.Unspecified;
		};

	function optionalFlag():Null<Bool>
		return switch input.scalar() {
			case 0: false;
			case 1: true;
			case _: null;
		};

	function textMap():Map<String, String> {
		var result:Map<String, String> = [];
		for (_ in 0...input.count()) {
			var key = input.text();
			result.set(key, input.text());
		}
		return result;
	}

	function cells(arguments:Array<compiler.types.TypedAst.TypedArgument>):Map<TypedLocal, String> {
		var result:Map<TypedLocal, String> = [];
		for (_ in 0...input.count()) {
			var local = switch input.scalar() {
				case 0: TypedLocal.RECEIVER;
				case 1: arguments[input.count()].local;
				case 2:
					var text = input.text();
					new TypedLocal(text, optionalText());
				case _: throw new compiler.core.InternalError("invalid cell local in a module record");
			};
			result.set(local, input.text());
		}
		return result;
	}

	public function header():TypedFunction {
		var name = input.text();
		var role = switch input.scalar() {
			case 0: UserFunction;
			case 1: GenericFunction;
			case 2: LambdaFunction;
			case 3: IterationFunction;
			case 4: OtherFunction;
			case 5: DefaultArgumentsFunction;
			case 6:
				var subject = types.type();
				var operation:compiler.core.Provides.ProviderOperation = cast input.text();
				ProviderFunction(subject, operation);
			case _: throw new compiler.core.InternalError("invalid function role in a module record");
		};
		var origin = optionalText(), originKind:Null<compiler.types.TypedAst.FunctionOriginKind> = cast optionalText();
		var typeArguments = input.flag() ? types.types() : null;
		var owner = optionalText(),
			physicalOwner = optionalText(),
			isStatic = input.flag(),
			isConstructor = input.flag(),
			isInline = inlineRequest(),
			isKept = optionalFlag(),
			isExposed = optionalFlag(),
			isNullSafe = optionalFlag(),
			isNoGc = optionalFlag();
		var arguments:Array<compiler.types.TypedAst.TypedArgument> = [for (_ in 0...input.count()) {
			var text = input.text(), sourceName = optionalText(), type = types.type(), filledByCallee = optionalFlag();
			{
				local: new compiler.types.TypedAst.TypedLocal(text, sourceName),
				type: type,
				filledByCallee: filledByCallee
			};
		}];
		var result = types.type(),
			dispatchEntry = optionalText(),
			cells = cells(arguments),
			cellCaptures = textMap(),
			at = span(),
			warnings = diagnostics(),
			values = texts(),
			createdStart = input.count();
		var fn:TypedFunction = {
			name: name,
			role: role,
			origin: origin,
			originKind: cast originKind,
			typeArguments: typeArguments,
			owner: owner,
			physicalOwner: physicalOwner,
			isStatic: isStatic,
			isConstructor: isConstructor,
			isInline: isInline,
			isKept: isKept,
			isExposed: isExposed,
			isNullSafe: isNullSafe,
			isNoGc: isNoGc,
			arguments: arguments,
			result: result,
			dispatchEntry: dispatchEntry,
			cells: cells,
			cellCaptures: cellCaptures,
			span: at,
			warnings: warnings
		};
		fn.releasedReaches = TypedReaches.of(values, createdStart);
		return fn;
	}

	public function generatedClass():TypedClass {
		var name = input.text();
		if (input.flag()) {
			var origin = input.text(), arguments = types.types();
			return {
				name: name,
				specializationOrigin: origin,
				specializationArguments: arguments,
				isValue: false,
				isFlat: false,
				isPortable: false,
				isNativeValue: false,
				nativeLayouts: [],
				base: null,
				interfaces: [],
				fields: [],
				methods: [],
				span: SourceSpan.generated("restored specialization")
			};
		}
		var parameters = input.flag() ? texts() : null,
			isValue = input.flag(),
			isFlat = input.flag(),
			isPortable = input.flag(),
			isNativeValue = input.flag(),
			isNullSafe = input.flag(),
			base = optionalText(),
			interfaces = texts();
		var fields:Array<TypedField> = [for (_ in 0...input.count()) {
			var fieldName = input.text(),
				type = types.type(),
				initialized = input.flag(),
				isDynamicMethod = optionalFlag(),
				readAccess = access(),
				writeAccess = access(),
				isStatic = input.flag(),
				isInline = input.flag(),
				isFinal = input.flag(),
				nullSafetyOff = input.flag(),
				at = span();
			{
				name: fieldName,
				metadata: [],
				type: type,
				initializer: initialized ? compiler.types.typing.keypaths.KeyPathRuntime.nil(type, at) : null,
				inlineValue: null,
				isDynamicMethod: isDynamicMethod,
				readAccess: readAccess,
				writeAccess: writeAccess,
				isStatic: isStatic,
				isInline: isInline,
				isFinal: isFinal,
				span: at,
				nullSafetyOff: nullSafetyOff
			};
		}];
		var methods = [for (_ in 0...input.count()) header()];
		return {
			name: name,
			genericParameters: parameters,
			isValue: isValue,
			isFlat: isFlat,
			isPortable: isPortable,
			isNativeValue: isNativeValue,
			isNullSafe: isNullSafe,
			nativeLayouts: [],
			base: base,
			interfaces: interfaces,
			fields: fields,
			methods: methods,
			span: span()
		};
	}

	function access():Null<compiler.syntax.Ast.AstFieldAccess> {
		return switch input.scalar() {
			case -1: null;
			case 0: DefaultAccess;
			case 1: NullAccess;
			case 2: NeverAccess;
			case 3: GetAccess;
			case 4: SetAccess;
			case 5: DynamicAccess;
			case _: throw new compiler.core.InternalError("invalid field access in a module record");
		};
	}
}

private class SpanTag {
	public static inline final PLAIN = 0;
	public static inline final GENERATED = 1;
	public static inline final GENERATED_IN = 2;
	public static inline final DECLARATION = 3;
}
