package compiler.modules;

import compiler.compilation.SessionState;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstObjectField;
import compiler.syntax.Ast.AstReference;
import compiler.types.analysis.PurityInference;
import compiler.types.analysis.PurityInference.PurityTables;
import compiler.modules.ModuleRecordCodec.ModuleRecordReader;
import compiler.modules.ModuleRecordCodec.ModuleRecordWriter;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.TypeDescriptorContents.StoredTypeDescriptor;
import compiler.types.TypedAst.NativeConvention;
import compiler.types.TypedAst.TypedAnonymous;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedErasedStorage;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedInterfaceMethod;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedNative;
import compiler.types.TypedAst.TypedNativeFieldLayout;
import compiler.types.TypedAst.TypedNativeLayout;
import compiler.types.TypedDeclarations;
import compiler.types.TypedDeclarations.ModuleTypedDeclarations;

/**
 * Decoded session-wide declarations and build metadata restored from the query store (`StoredModuleCodec.readDeclarations`).
 */
typedef RestoredDeclarations = {
	declarations:TypedDeclarations,
	pure:Array<String>,
	noReturn:Array<String>,
	outsidePure:Array<String>,
	outsideNoReturn:Array<String>,
	annotatedPure:Array<String>, purityTables:Null<PurityTables>,
	moduleOrder:Array<String>,
	entryModule:String,
	aliasUniverseDigest:String,
	nativeAbiTarget:String,
	nativeOrder:Array<String>,
	demandRoots:String,
	typeDescriptors:Array<StoredTypeDescriptor>,
	anonymousTypes:Array<TypedAnonymous>,
	lifetimeGroups:Map<String, String>
}

/**
 * Binary codecs for per-module source declaration headers (`ModuleTypedDeclarations`) and session-wide generated declarations
 * (`StoredDeclarations`), plus the `--check-reuse` structural comparators on source declaration headers (`StoredModules`).
 */
class StoredModuleCodec {
	/** Structural equality on persisted source-declaration headers (independent of `Array<AnonymousField>` object sharing). */
	public static function sameModuleDeclarations(left:ModuleTypedDeclarations, right:ModuleTypedDeclarations):Bool {
		if (left.classes.length != right.classes.length || left.enums.length != right.enums.length
			|| left.interfaces.length != right.interfaces.length || left.natives.length != right.natives.length)
			return false;
		for (i in 0...left.classes.length)
			if (!sameSourceClass(left.classes[i], right.classes[i]))
				return false;
		for (i in 0...left.enums.length)
			if (!sameSourceEnum(left.enums[i], right.enums[i]))
				return false;
		for (i in 0...left.interfaces.length)
			if (!sameSourceInterface(left.interfaces[i], right.interfaces[i]))
				return false;
		for (i in 0...left.natives.length)
			if (!sameSourceNative(left.natives[i], right.natives[i]))
				return false;
		return true;
	}

	static function sameTexts(left:Null<Array<String>>, right:Null<Array<String>>):Bool {
		if (left == null || right == null)
			return left == null && right == null;
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i] != right[i])
				return false;
		return true;
	}

	static function sameTypes(left:Array<compiler.types.Type.CompilerType>,
			right:Array<compiler.types.Type.CompilerType>):Bool {
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (!compiler.types.TypeRelations.equals(left[i], right[i]))
				return false;
		return true;
	}

	static function sameSpan(left:compiler.core.Source.SourceSpan, right:compiler.core.Source.SourceSpan):Bool
		return left.start == right.start && left.end == right.end && left.file.path == right.file.path;

	static function sameMetadata(left:Array<AstMetadata>, right:Array<AstMetadata>):Bool {
		if (left.length != right.length)
			return false;
		for (i in 0...left.length) {
			var a = left[i], b = right[i];
			if (a.name != b.name || a.arguments.length != b.arguments.length || !sameSpan(a.span, b.span))
				return false;
			for (ai in 0...a.arguments.length)
				if (!sameMetadataExpression(a.arguments[ai], b.arguments[ai]))
					return false;
		}
		return true;
	}

	static function sameMetadataExpression(left:AstExpression, right:AstExpression):Bool
		return switch [left, right] {
			case [IntegerLiteral(a, sa), IntegerLiteral(b, sb)]: a == b && sameSpan(sa, sb);
			case [HexBitsLiteral(a, sa), HexBitsLiteral(b, sb)]: a == b && sameSpan(sa, sb);
			case [Int64Literal(a, sa), Int64Literal(b, sb)]: a == b && sameSpan(sa, sb);
			case [FloatLiteral(a, sa), FloatLiteral(b, sb)]: a == b && sameSpan(sa, sb);
			case [StringLiteral(a, sa), StringLiteral(b, sb)]: a == b && sameSpan(sa, sb);
			case [BoolLiteral(a, sa), BoolLiteral(b, sb)]: a == b && sameSpan(sa, sb);
			case [NullLiteral(sa), NullLiteral(sb)]: sameSpan(sa, sb);
			case [Variable(a, sa, ra), Variable(b, sb, rb)]:
				a == b && sameSpan(sa, sb) && sameReference(ra, rb);
			case [Member(oa, na, sa), Member(ob, nb, sb)]:
				na == nb && sameSpan(sa, sb) && sameMetadataExpression(oa, ob);
			case [Negate(a, sa), Negate(b, sb)]: sameSpan(sa, sb) && sameMetadataExpression(a, b);
			case [ArrayLiteral(a, sa), ArrayLiteral(b, sb)]:
				sameSpan(sa, sb) && sameMetadataExpressions(a, b);
			case [ObjectLiteral(fa, sa), ObjectLiteral(fb, sb)]:
				if (!sameSpan(sa, sb) || fa.length != fb.length)
					false;
				else {
					var same = true;
					for (i in 0...fa.length)
						if (fa[i].name != fb[i].name || !sameSpan(fa[i].span, fb[i].span)
							|| !sameMetadataExpression(fa[i].value, fb[i].value)) {
							same = false;
							break;
						}
					same;
				}
			case [NamedArgument(na, va, sa), NamedArgument(nb, vb, sb)]:
				na == nb && sameSpan(sa, sb) && sameMetadataExpression(va, vb);
			case [Call(na, aa, sa, ra), Call(nb, ab, sb, rb)]:
				na == nb && sameSpan(sa, sb) && sameReference(ra, rb) && sameMetadataExpressions(aa, ab);
			case [MethodCall(oa, na, aa, sa), MethodCall(ob, nb, ab, sb)]:
				na == nb && sameSpan(sa, sb) && sameMetadataExpression(oa, ob) && sameMetadataExpressions(aa, ab);
			case [EmptyExpression(sa), EmptyExpression(sb)]: sameSpan(sa, sb);
			default: false;
		};

	static function sameMetadataExpressions(left:Array<AstExpression>, right:Array<AstExpression>):Bool {
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (!sameMetadataExpression(left[i], right[i]))
				return false;
		return true;
	}

	static function sameReference(left:Null<AstReference>, right:Null<AstReference>):Bool
		return left == null || right == null ? left == null && right == null
			: left.isBare == right.isBare && left.written == right.written;

	static function sameSourceClass(left:TypedClass, right:TypedClass):Bool {
		if (left.name != right.name || !sameTexts(left.genericParameters, right.genericParameters)
			|| left.isValue != right.isValue || left.isFlat != right.isFlat || left.isPortable != right.isPortable
			|| left.isNativeValue != right.isNativeValue || (left.isNullSafe == true) != (right.isNullSafe == true)
			|| left.base != right.base
			|| !sameTexts(left.interfaces, right.interfaces) || left.fields.length != right.fields.length
			|| left.nativeLayouts.length != right.nativeLayouts.length || !sameSpan(left.span, right.span))
			return false;
		for (i in 0...left.fields.length) {
			var lf = left.fields[i], rf = right.fields[i];
			if (lf.name != rf.name || !compiler.types.TypeRelations.equals(lf.type, rf.type)
				|| lf.isDynamicMethod != rf.isDynamicMethod || lf.readAccess != rf.readAccess
				|| lf.writeAccess != rf.writeAccess || lf.isStatic != rf.isStatic || lf.isInline != rf.isInline
				|| TypedAstTools.hasInitializer(lf) != TypedAstTools.hasInitializer(rf)
				|| lf.nullSafetyOff != rf.nullSafetyOff
				|| lf.isFinal != rf.isFinal || !sameSpan(lf.span, rf.span)
				|| !sameMetadata(lf.metadata, rf.metadata))
				return false;
		}
		var lm = [for (m in left.methods) if (!isSynthesizedFieldConstructor(left, m)) m],
			rm = [for (m in right.methods) if (!isSynthesizedFieldConstructor(right, m)) m];
		if (lm.length != rm.length)
			return false;
		for (i in 0...lm.length) {
			var a = lm[i], b = rm[i];
			if (a.name != b.name || a.owner != b.owner || a.isStatic != b.isStatic || a.isConstructor != b.isConstructor
				|| a.dispatchEntry != b.dispatchEntry || a.arguments.length != b.arguments.length
				|| !compiler.types.TypeRelations.equals(a.result, b.result) || !sameSpan(a.span, b.span))
				return false;
			for (ai in 0...a.arguments.length) {
				var la = a.arguments[ai], ra = b.arguments[ai];
				if ((la.local.sourceName ?? la.local.text) != (ra.local.sourceName ?? ra.local.text)
					|| !compiler.types.TypeRelations.equals(la.type, ra.type))
					return false;
			}
		}
		return true;
	}

	static function sameSourceEnum(left:TypedEnum, right:TypedEnum):Bool {
		if (left.name != right.name || (left.isRecursive ?? false) != (right.isRecursive ?? false)
			|| (left.equatable ?? false) != (right.equatable ?? false)
			|| (left.hashable ?? false) != (right.hashable ?? false) || left.cases.length != right.cases.length
			|| !sameMetadata(left.metadata, right.metadata)
			|| !sameSpan(left.span, right.span))
			return false;
		for (i in 0...left.cases.length) {
			var lc = left.cases[i], rc = right.cases[i];
			if (lc.name != rc.name || !sameTypes(lc.params, rc.params) || !sameMetadata(lc.metadata, rc.metadata)
				|| !sameSpan(lc.span, rc.span))
				return false;
		}
		return true;
	}

	static function sameSourceInterface(left:TypedInterface, right:TypedInterface):Bool {
		if (left.name != right.name || !sameTexts(left.bases, right.bases)
			|| left.methods.length != right.methods.length)
			return false;
		for (i in 0...left.methods.length) {
			var lm = left.methods[i], rm = right.methods[i];
			if (lm.name != rm.name || !sameTypes(lm.arguments, rm.arguments)
				|| !compiler.types.TypeRelations.equals(lm.result, rm.result))
				return false;
		}
		return true;
	}

	static function sameSourceNative(left:TypedNative, right:TypedNative):Bool
		return left.name == right.name && left.library == right.library && left.symbol == right.symbol
			&& sameTypes(left.arguments, right.arguments)
			&& compiler.types.TypeRelations.equals(left.result, right.result) && switch [
				left.convention,
				right.convention
			] {
				case [HashLinkNative, HashLinkNative]: true;
				case [CNative(ls, lb), CNative(rs, rb)]: ls == rs && lb == rb;
				default: false;
			};

	public static function writeModuleDeclarations(writer:ModuleRecordWriter,
			declarations:Null<ModuleTypedDeclarations>):Void {
		var output = writer.output;
		output.flag(declarations != null);
		if (declarations == null)
			return;
		output.count(declarations.classes.length);
		for (entry in declarations.classes)
			writeSourceClass(writer, entry);
		output.count(declarations.enums.length);
		for (entry in declarations.enums)
			writeSourceEnum(writer, entry);
		output.count(declarations.interfaces.length);
		for (entry in declarations.interfaces)
			writeSourceInterface(writer, entry);
		output.count(declarations.natives.length);
		for (entry in declarations.natives)
			writeSourceNative(writer, entry);
	}

	public static function readModuleDeclarations(reader:ModuleRecordReader):Null<ModuleTypedDeclarations> {
		var input = reader.input;
		if (!input.flag())
			return null;
		var classes = [for (_ in 0...input.count()) readSourceClass(reader)];
		var enums = [for (_ in 0...input.count()) readSourceEnum(reader)];
		var interfaces = [for (_ in 0...input.count()) readSourceInterface(reader)];
		var natives = [for (_ in 0...input.count()) readSourceNative(reader)];
		return new ModuleTypedDeclarations(classes, enums, interfaces, natives);
	}

	static function isSynthesizedFieldConstructor(entry:TypedClass, method:TypedFunction):Bool
		return method.isConstructor && method.arguments.length == 0 && method.span.start == entry.span.start
			&& method.span.end == entry.span.end && method.span.file.origin == entry.span.file.origin;

	static function writeErasedStorage(writer:ModuleRecordWriter, storage:Null<TypedErasedStorage>):Void {
		var output = writer.output;
		output.flag(storage != null);
		if (storage == null)
			return;
		writer.texts(storage.parameters);
		output.count(storage.arrays.length);
		for (array in storage.arrays) {
			output.text(array.field);
			writer.types.type(array.element);
		}
		writer.types.types(storage.baseArguments);
	}

	static function readErasedStorage(reader:ModuleRecordReader):Null<TypedErasedStorage> {
		var input = reader.input;
		if (!input.flag())
			return null;
		var parameters = reader.texts(), arrays = [for (_ in 0...input.count()) {
			var field = input.text();
			{field: field, element: reader.types.type()};
		}];
		return {parameters: parameters, arrays: arrays, baseArguments: reader.types.types()};
	}

	static function writeSourceClass(writer:ModuleRecordWriter, entry:TypedClass):Void {
		var output = writer.output;
		output.text(entry.name);
		var parameters = entry.genericParameters;
		output.flag(parameters != null);
		if (parameters != null)
			writer.texts(parameters);
		output.flag(entry.isValue);
		output.flag(entry.isFlat);
		output.flag(entry.isPortable);
		output.flag(entry.isNativeValue);
		output.flag(entry.isNullSafe == true);
		output.count(entry.nativeLayouts.length);
		for (layout in entry.nativeLayouts) {
			output.text(layout.target);
			output.count(layout.size);
			output.count(layout.alignment);
			output.count(layout.fields.length);
			for (field in layout.fields) {
				output.text(field.name);
				output.count(field.offset);
				output.count(field.size);
				output.count(field.alignment);
			}
		}
		writer.optionalText(entry.base);
		writeErasedStorage(writer, entry.erasedStorage);
		writer.texts(entry.interfaces);
		output.count(entry.fields.length);
		for (field in entry.fields) {
			output.text(field.name);
			writer.types.type(field.type);
			writeOptionalFlag(output, field.isDynamicMethod);
			writeAccess(output, field.readAccess);
			writeAccess(output, field.writeAccess);
			output.flag(field.isStatic);
			output.flag(field.isInline);
			output.flag(field.isFinal);
			output.flag(field.nullSafetyOff);
			writeMetadata(writer, field.metadata);
			output.flag(TypedAstTools.hasInitializer(field));
			writer.span(field.span);
			var fieldWarnings = field.warnings;
			writer.diagnostics(fieldWarnings == null || fieldWarnings.length == 0 ? null : fieldWarnings);
		}
		var methods = [
			for (method in entry.methods)
				if (!isSynthesizedFieldConstructor(entry, method)) method
		];
		output.count(methods.length);
		for (method in methods)
			writeMethodSignature(writer, method);
		writer.span(entry.span);
	}

	static function readSourceClass(reader:ModuleRecordReader):TypedClass {
		var input = reader.input;
		var name = input.text(),
			parameters = input.flag() ? reader.texts() : null,
			isValue = input.flag(),
			isFlat = input.flag(),
			isPortable = input.flag(),
			isNativeValue = input.flag(),
			isNullSafe = input.flag();
		var nativeLayouts:Array<TypedNativeLayout> = [for (_ in 0...input.count()) {
			var target = input.text(), size = input.count(), alignment = input.count();
			var layoutFields:Array<TypedNativeFieldLayout> = [for (_ in 0...input.count()) {
				var fieldName = input.text(), offset = input.count(), fieldSize = input.count();
				{
					name: fieldName,
					offset: offset,
					size: fieldSize,
					alignment: input.count()
				};
			}];
			{
				target: target,
				size: size,
				alignment: alignment,
				fields: layoutFields
			};
		}];
		var base = reader.optionalText(),
			erasedStorage = readErasedStorage(reader),
			interfaces = reader.texts();
		var fields:Array<TypedField> = [for (_ in 0...input.count()) {
			var fieldName = input.text(),
				type = reader.types.type(),
				isDynamicMethod = readOptionalFlag(input),
				readMode = readAccess(input),
				writeMode = readAccess(input),
				isStatic = input.flag(),
				isInline = input.flag(),
				isFinal = input.flag(),
				nullSafetyOff = input.flag(),
				metadata = readMetadata(reader),
				hasInit = input.flag(),
				at = reader.span(),
				warnings = reader.diagnostics();
			{
				name: fieldName,
				metadata: metadata,
				type: type,
				initializer: null,
				inlineValue: null,
				isDynamicMethod: isDynamicMethod,
				readAccess: readMode,
				writeAccess: writeMode,
				isStatic: isStatic,
				isInline: isInline,
				isFinal: isFinal,
				span: at,
				nullSafetyOff: nullSafetyOff,
				warnings: warnings,
				hasStoredInitializer: hasInit
			};
		}];
		var methods = [for (_ in 0...input.count()) readMethodSignature(reader)];
		return {
			name: name,
			genericParameters: parameters,
			isValue: isValue,
			isFlat: isFlat,
			isPortable: isPortable,
			isNativeValue: isNativeValue,
			isNullSafe: isNullSafe,
			nativeLayouts: nativeLayouts,
			base: base,
			erasedStorage: erasedStorage,
			interfaces: interfaces,
			fields: fields,
			methods: methods,
			span: reader.span()
		};
	}

	static function writeMethodSignature(writer:ModuleRecordWriter, fn:TypedFunction):Void {
		var output = writer.output;
		output.text(fn.name);
		writer.optionalText(fn.owner);
		output.flag(fn.isStatic);
		output.flag(fn.isConstructor);
		output.count(fn.arguments.length);
		for (argument in fn.arguments) {
			output.text(argument.local.sourceName ?? argument.local.text);
			writer.types.type(argument.type);
		}
		writer.types.type(fn.result);
		writer.optionalText(fn.dispatchEntry);
		writer.span(fn.span);
	}

	static function readMethodSignature(reader:ModuleRecordReader):TypedFunction {
		var input = reader.input;
		var name = input.text(),
			owner = reader.optionalText(),
			isStatic = input.flag(),
			isConstructor = input.flag();
		var arguments:Array<compiler.types.TypedAst.TypedArgument> = [for (_ in 0...input.count()) {
			var text = input.text();
			{
				local: new TypedLocal(text), type: reader.types.type()
			};
		}];
		var result = reader.types.type(), dispatchEntry = reader.optionalText(), at = reader.span();
		return {
			name: name,
			role: UserFunction,
			owner: owner,
			isStatic: isStatic,
			isConstructor: isConstructor,
			arguments: arguments,
			result: result,
			dispatchEntry: dispatchEntry,
			cells: [],
			cellCaptures: [],
			span: at
		};
	}

	static function writeSourceEnum(writer:ModuleRecordWriter, entry:TypedEnum):Void {
		var output = writer.output;
		output.text(entry.name);
		output.flag(entry.isRecursive ?? false);
		output.flag(entry.equatable ?? false);
		output.flag(entry.hashable ?? false);
		writeMetadata(writer, entry.metadata);
		output.count(entry.cases.length);
		for (caseDecl in entry.cases) {
			output.text(caseDecl.name);
			writeMetadata(writer, caseDecl.metadata);
			writer.types.types(caseDecl.params);
			writer.span(caseDecl.span);
		}
		writer.span(entry.span);
	}

	static function readSourceEnum(reader:ModuleRecordReader):TypedEnum {
		var input = reader.input;
		var name = input.text(),
			isRecursive = input.flag(),
			equatable = input.flag(),
			hashable = input.flag(),
			metadata = readMetadata(reader);
		var cases:Array<compiler.types.TypedAst.TypedEnumCase> = [for (_ in 0...input.count()) {
			var caseName = input.text(), caseMetadata = readMetadata(reader), params = reader.types.types();
			{
				name: caseName,
				metadata: caseMetadata,
				params: params,
				span: reader.span()
			};
		}];
		return {
			name: name,
			isRecursive: isRecursive,
			equatable: equatable,
			hashable: hashable,
			metadata: metadata,
			cases: cases,
			span: reader.span()
		};
	}

	static function writeMetadata(writer:ModuleRecordWriter, metadata:Array<AstMetadata>):Void {
		var output = writer.output;
		output.count(metadata.length);
		for (entry in metadata) {
			output.text(entry.name);
			writer.span(entry.span);
			output.count(entry.arguments.length);
			for (argument in entry.arguments)
				writeMetadataExpression(writer, argument);
		}
	}

	static function readMetadata(reader:ModuleRecordReader):Array<AstMetadata> {
		var input = reader.input;
		return [for (_ in 0...input.count()) {
			var name = input.text(), at = reader.span();
			var arguments:Array<AstExpression> = [for (_ in 0...input.count()) readMetadataExpression(reader)];
			{
				name: name,
				arguments: arguments,
				span: at
			};
		}];
	}

	static function writeReference(writer:ModuleRecordWriter, reference:Null<AstReference>):Void {
		var output = writer.output;
		output.flag(reference != null);
		if (reference != null) {
			output.flag(reference.isBare);
			writer.optionalText(reference.written);
		}
	}

	static function readReference(reader:ModuleRecordReader):Null<AstReference> {
		var input = reader.input;
		if (!input.flag())
			return null;
		var isBare = input.flag(), written = reader.optionalText();
		return AstReference.of(isBare, written);
	}

	static function writeMetadataExpression(writer:ModuleRecordWriter, expr:AstExpression):Void {
		var output = writer.output;
		switch expr {
			case IntegerLiteral(value, span):
				output.scalar(1);
				output.int(value);
				writer.span(span);
			case HexBitsLiteral(bits, span):
				output.scalar(2);
				output.int(bits);
				writer.span(span);
			case Int64Literal(value, span):
				output.scalar(3);
				output.int(value.high);
				output.int(value.low);
				writer.span(span);
			case FloatLiteral(value, span):
				output.scalar(4);
				output.float(value);
				writer.span(span);
			case StringLiteral(value, span):
				output.scalar(5);
				output.text(value);
				writer.span(span);
			case BoolLiteral(value, span):
				output.scalar(6);
				output.flag(value);
				writer.span(span);
			case NullLiteral(span):
				output.scalar(7);
				writer.span(span);
			case Variable(name, span, reference):
				output.scalar(8);
				output.text(name);
				writer.span(span);
				writeReference(writer, reference);
			case Member(object, name, span):
				output.scalar(9);
				writeMetadataExpression(writer, object);
				output.text(name);
				writer.span(span);
			case Negate(value, span):
				output.scalar(10);
				writeMetadataExpression(writer, value);
				writer.span(span);
			case ArrayLiteral(values, span):
				output.scalar(11);
				output.count(values.length);
				for (value in values)
					writeMetadataExpression(writer, value);
				writer.span(span);
			case ObjectLiteral(fields, span):
				output.scalar(12);
				output.count(fields.length);
				for (field in fields) {
					output.text(field.name);
					writeMetadataExpression(writer, field.value);
					writer.span(field.span);
				}
				writer.span(span);
			case NamedArgument(name, value, span):
				output.scalar(13);
				output.text(name);
				writeMetadataExpression(writer, value);
				writer.span(span);
			case Call(name, arguments, span, reference):
				output.scalar(14);
				output.text(name);
				output.count(arguments.length);
				for (argument in arguments)
					writeMetadataExpression(writer, argument);
				writer.span(span);
				writeReference(writer, reference);
			case MethodCall(object, name, arguments, span):
				output.scalar(15);
				writeMetadataExpression(writer, object);
				output.text(name);
				output.count(arguments.length);
				for (argument in arguments)
					writeMetadataExpression(writer, argument);
				writer.span(span);
			default:
				output.scalar(0);
				writer.span(compiler.syntax.Parser.expressionSpan(expr));
		}
	}

	static function readMetadataExpression(reader:ModuleRecordReader):AstExpression {
		var input = reader.input;
		return switch input.scalar() {
			case 1:
				var value = input.int();
				IntegerLiteral(value, reader.span());
			case 2:
				var bits = input.int();
				HexBitsLiteral(bits, reader.span());
			case 3:
				var high = input.int(), low = input.int();
				Int64Literal(haxe.Int64.make(high, low), reader.span());
			case 4:
				var value = input.float();
				FloatLiteral(value, reader.span());
			case 5:
				var value = input.text();
				StringLiteral(value, reader.span());
			case 6:
				var value = input.flag();
				BoolLiteral(value, reader.span());
			case 7:
				NullLiteral(reader.span());
			case 8:
				var name = input.text(), at = reader.span(), reference = readReference(reader);
				Variable(name, at, reference);
			case 9:
				var object = readMetadataExpression(reader), name = input.text();
				Member(object, name, reader.span());
			case 10:
				var value = readMetadataExpression(reader);
				Negate(value, reader.span());
			case 11:
				var values:Array<AstExpression> = [for (_ in 0...input.count()) readMetadataExpression(reader)];
				ArrayLiteral(values, reader.span());
			case 12:
				var fields:Array<AstObjectField> = [for (_ in 0...input.count()) {
					var fieldName = input.text(), value = readMetadataExpression(reader);
					{
						name: fieldName,
						value: value,
						span: reader.span()
					};
				}];
				ObjectLiteral(fields, reader.span());
			case 13:
				var name = input.text(), value = readMetadataExpression(reader);
				NamedArgument(name, value, reader.span());
			case 14:
				var name = input.text();
				var arguments:Array<AstExpression> = [for (_ in 0...input.count()) readMetadataExpression(reader)];
				var at = reader.span(), reference = readReference(reader);
				Call(name, arguments, at, reference);
			case 15:
				var object = readMetadataExpression(reader), name = input.text();
				var arguments:Array<AstExpression> = [for (_ in 0...input.count()) readMetadataExpression(reader)];
				MethodCall(object, name, arguments, reader.span());
			case 0:
				EmptyExpression(reader.span());
			case _:
				throw new compiler.core.InternalError("invalid metadata expression tag in a module declaration record");
		};
	}

	static function writeSourceInterface(writer:ModuleRecordWriter, entry:TypedInterface):Void {
		var output = writer.output;
		output.text(entry.name);
		writer.texts(entry.bases);
		output.count(entry.methods.length);
		for (method in entry.methods) {
			output.text(method.name);
			writer.types.types(method.arguments);
			writer.types.type(method.result);
		}
	}

	static function readSourceInterface(reader:ModuleRecordReader):TypedInterface {
		var input = reader.input;
		var name = input.text(), bases = reader.texts();
		var methods:Array<TypedInterfaceMethod> = [for (_ in 0...input.count()) {
			var methodName = input.text(), arguments = reader.types.types();
			{
				name: methodName,
				arguments: arguments,
				result: reader.types.type()
			};
		}];
		return {
			name: name,
			bases: bases,
			methods: methods
		};
	}

	static function writeSourceNative(writer:ModuleRecordWriter, entry:TypedNative):Void {
		var output = writer.output;
		output.text(entry.name);
		output.text(entry.library);
		output.text(entry.symbol);
		writer.types.types(entry.arguments);
		writer.types.type(entry.result);
		switch entry.convention {
			case HashLinkNative:
				output.flag(false);
			case CNative(signature, blocking):
				output.flag(true);
				output.text(signature);
				output.flag(blocking);
		}
	}

	static function readSourceNative(reader:ModuleRecordReader):TypedNative {
		var input = reader.input;
		var name = input.text(),
			library = input.text(),
			symbol = input.text(),
			arguments = reader.types.types(),
			result = reader.types.type();
		var convention = input.flag() ? {
			var signature = input.text();
			NativeConvention.CNative(signature, input.flag());
		} : NativeConvention.HashLinkNative;
		return {
			name: name,
			library: library,
			symbol: symbol,
			arguments: arguments,
			result: result,
			convention: convention
		};
	}

	static function writeOptionalFlag(output:QueryStoreWriter, value:Null<Bool>):Void
		output.scalar(value == null ? 2 : value ? 1 : 0);

	static function readOptionalFlag(input:QueryStoreReader):Null<Bool>
		return switch input.scalar() {
			case 0: false;
			case 1: true;
			case _: null;
		};

	static function writeAccess(output:QueryStoreWriter, value:Null<compiler.syntax.Ast.AstFieldAccess>):Void
		output.scalar(value == null ? -1 : switch value {
			case DefaultAccess: 0;
			case NullAccess: 1;
			case NeverAccess: 2;
			case GetAccess: 3;
			case SetAccess: 4;
			case DynamicAccess: 5;
		});

	static function readAccess(input:QueryStoreReader):Null<compiler.syntax.Ast.AstFieldAccess>
		return switch input.scalar() {
			case -1: null;
			case 0: DefaultAccess;
			case 1: NullAccess;
			case 2: NeverAccess;
			case 3: GetAccess;
			case 4: SetAccess;
			case 5: DynamicAccess;
			case _: throw new compiler.core.InternalError("invalid field access in a module declaration record");
		};

	static function sortedKeys<T>(values:Map<String, T>):Array<String> {
		var keys = [for (name in values.keys()) name];
		keys.sort(Reflect.compare);
		return keys;
	}

	static function writeLists(writer:ModuleRecordWriter, values:Map<String, Array<String>>):Void {
		var keys = sortedKeys(values);
		writer.texts(keys);
		for (key in keys) {
			var list = (values.get(key) ?? []).copy();
			list.sort(Reflect.compare);
			writer.texts(list);
		}
	}

	static function readLists(reader:ModuleRecordReader):Map<String, Array<String>>
		return [for (key in reader.texts()) key => reader.texts()];

	/**
	 * The declarations retention takes from the last build (`FrontendCompilation.retainedFromPrevious`): the classes and enums no
	 * source declares, and the generic instances mapped to their owners. A source declaration is typed again after a restart, which
	 * the reuse of the last build's declarations (`ProgramTyper.declarationsKept`) never does, as the semantic program it needs is
	 * not stored.
	 */
	public static function writeDeclarations(writer:ModuleRecordWriter, declarations:StoredDeclarations):Void {
		var output = writer.output;
		var storable = declarations.present;
		for (entry in declarations.classes)
			if (!ModuleRecordWriter.storable(entry))
				storable = false;
		output.flag(storable);
		if (!storable)
			return;
		output.count(declarations.classes.length);
		for (entry in declarations.classes) {
			var origin = entry.specializationOrigin, arguments = entry.specializationArguments;
			output.flag(origin != null && arguments != null);
			if (origin != null && arguments != null) {
				output.text(origin);
				writer.types.types(arguments);
				writeSourceClass(writer, entry);
			} else
				writer.generatedClass(entry);
		}
		output.count(declarations.enums.length);
		for (entry in declarations.enums) {
			output.text(entry.specializationOrigin ?? "");
			writer.types.types(entry.specializationArguments ?? []);
			writeSourceEnum(writer, entry);
		}
		var pairs = declarations.aliases.length >> 1;
		output.count(pairs);
		for (index in 0...pairs) {
			output.text(declarations.aliases[index * 2]);
			output.text(declarations.aliases[index * 2 + 1]);
		}
		writer.texts(declarations.pure);
		writer.texts(declarations.noReturn);
		writer.texts(declarations.outsidePure);
		writer.texts(declarations.outsideNoReturn);
		writer.texts(declarations.annotatedPure);
		var tables = declarations.purityTables;
		output.flag(tables != null);
		if (tables != null) {
			writer.texts(sortedKeys(tables.overridden));
			writeLists(writer, tables.overrideFamilies);
			writeLists(writer, tables.getters);
			writer.texts(sortedKeys(tables.setters));
			writer.texts(sortedKeys(tables.constructors));
		}
		writer.texts(declarations.moduleOrder);
		output.text(declarations.entryModule);
		output.text(declarations.aliasUniverseDigest);
		output.text(declarations.nativeAbiTarget);
		writer.texts(declarations.nativeOrder);
		output.text(declarations.demandRoots);
		output.count(declarations.typeDescriptors.length);
		for (desc in declarations.typeDescriptors) {
			output.text(desc.name);
			writer.optionalText(desc.base);
			writer.texts(desc.ownInstanceFields);
			writer.texts(desc.classFields);
			writer.texts(desc.cases);
			output.count(desc.runtimeKind);
			output.count(desc.runtimeArity);
		}
		var lifetimePairs = declarations.lifetimeGroups.length >> 1;
		output.count(lifetimePairs);
		for (index in 0...lifetimePairs) {
			output.text(declarations.lifetimeGroups[index * 2]);
			output.text(declarations.lifetimeGroups[index * 2 + 1]);
		}
		output.count(declarations.anonymousTypes.length);
		for (structure in declarations.anonymousTypes) {
			output.text(structure.name);
			output.count(structure.fields.length);
			for (field in structure.fields) {
				output.text(field.name);
				writer.types.type(field.type);
				output.flag(field.optional);
				output.flag(field.isFinal);
				output.flag(field.readOnly == true);
			}
		}
	}

	public static function readDeclarations(reader:ModuleRecordReader):RestoredDeclarations {
		var input = reader.input;
		var classes:Array<TypedClass> = [for (_ in 0...input.count()) {
			if (input.flag()) {
				var origin = input.text(), arguments = reader.types.types(), baseClass = readSourceClass(reader);
				{
					name: baseClass.name,
					genericParameters: baseClass.genericParameters,
					specializationOrigin: origin,
					specializationArguments: arguments,
					isValue: baseClass.isValue,
					isFlat: baseClass.isFlat,
					isPortable: baseClass.isPortable,
					isNativeValue: baseClass.isNativeValue,
					isNullSafe: baseClass.isNullSafe,
					nativeLayouts: baseClass.nativeLayouts,
					base: baseClass.base,
					erasedStorage: baseClass.erasedStorage,
					interfaces: baseClass.interfaces,
					fields: baseClass.fields,
					methods: baseClass.methods,
					span: baseClass.span
				};
			} else
				reader.generatedClass();
		}];
		var enums:Array<TypedEnum> = [for (_ in 0...input.count()) {
			var origin = input.text(), arguments = reader.types.types(), baseEnum = readSourceEnum(reader);
			{
				name: baseEnum.name,
				specializationOrigin: origin,
				specializationArguments: arguments,
				isRecursive: baseEnum.isRecursive,
				equatable: baseEnum.equatable,
				hashable: baseEnum.hashable,
				metadata: baseEnum.metadata,
				cases: baseEnum.cases,
				span: baseEnum.span
			};
		}];
		var aliases:Map<String, String> = [];
		for (_ in 0...input.count()) {
			var key = input.text();
			aliases.set(key, input.text());
		}
		var pure = reader.texts(),
			noReturn = reader.texts(),
			outsidePure = reader.texts(),
			outsideNoReturn = reader.texts(),
			annotatedPure = reader.texts(),
			purityTables:Null<PurityTables> = input.flag() ? {
				overridden: [for (key in reader.texts()) key => true],
				overrideFamilies: readLists(reader),
				getters: readLists(reader),
				setters: [for (key in reader.texts()) key => true],
				constructors: [for (key in reader.texts()) key => true]
			} : null,
			moduleOrder = reader.texts(),
			entryModule = input.text(),
			aliasUniverseDigest = input.text(),
			nativeAbiTarget = input.text(),
			nativeOrder = reader.texts(),
			demandRoots = input.text();
		var typeDescriptors:Array<StoredTypeDescriptor> = [for (_ in 0...input.count()) {
			var name = input.text(),
				base = reader.optionalText(),
				ownInstanceFields = reader.texts(),
				classFields = reader.texts(),
				cases = reader.texts(),
				runtimeKind = input.count(),
				runtimeArity = input.count();
			{
				name: name,
				base: base,
				ownInstanceFields: ownInstanceFields,
				classFields: classFields,
				cases: cases,
				runtimeKind: runtimeKind,
				runtimeArity: runtimeArity
			};
		}];
		var lifetimeGroups:Map<String, String> = [];
		for (_ in 0...input.count()) {
			var key = input.text();
			lifetimeGroups.set(key, input.text());
		}
		var anonymousTypes:Array<TypedAnonymous> = [for (_ in 0...input.count()) {
			var structureName = input.text();
			var fields:Array<compiler.types.Type.AnonymousField> = [for (_ in 0...input.count()) {
				var fieldName = input.text(),
					type = reader.types.type(),
					optional = input.flag(),
					isFinal = input.flag();
				{
					name: fieldName,
					type: type,
					optional: optional,
					isFinal: isFinal,
					readOnly: input.flag() ? true : null
				};
			}];
			{
				name: structureName, fields: fields
			};
		}];
		return {
			declarations: new TypedDeclarations(classes, enums, [], [], aliases),
			pure: pure,
			noReturn: noReturn,
			outsidePure: outsidePure,
			outsideNoReturn: outsideNoReturn,
			annotatedPure: annotatedPure, purityTables: purityTables,
			moduleOrder: moduleOrder,
			entryModule: entryModule,
			aliasUniverseDigest: aliasUniverseDigest,
			nativeAbiTarget: nativeAbiTarget,
			nativeOrder: nativeOrder,
			demandRoots: demandRoots,
			typeDescriptors: typeDescriptors,
			anonymousTypes: anonymousTypes,
			lifetimeGroups: lifetimeGroups
		};
	}
}

/**
 * What a store holds of a build's declarations (`StoredModuleCodec.writeDeclarations`): the classes no source declares, the enum
 * specializations, the owner aliases, purity answers, runtime type descriptors, and session build metadata.
 */
class StoredDeclarations {
	/** Whether a build had declarations at all. */
	public final present:Bool;

	public final classes:Array<TypedClass>;
	public final enums:Array<TypedEnum>;

	/** The aliases as key, owner pairs, by key. */
	public final aliases:Array<String>;

	public final pure:Array<String>;
	public final noReturn:Array<String>;

	/** The purity answers kept for what the program no longer declares (`ProgramPurity.sortedOutsideKeys`). */
	public final outsidePure:Array<String>;

	public final outsideNoReturn:Array<String>;
	public final annotatedPure:Array<String>;
	public final purityTables:Null<PurityTables>;
	public final moduleOrder:Array<String>;
	public final entryModule:String;
	public final aliasUniverseDigest:String;
	public final nativeAbiTarget:String;
	public final nativeOrder:Array<String>;
	public final demandRoots:String;
	public final typeDescriptors:Array<StoredTypeDescriptor>;
	public final anonymousTypes:Array<TypedAnonymous>;

	/** Lifetime groups as key, group pairs, by key. */
	public final lifetimeGroups:Array<String>;

	function new(present:Bool, classes:Array<TypedClass>, enums:Array<TypedEnum>, aliases:Array<String>,
			pure:Array<String>, noReturn:Array<String>, outsidePure:Array<String>, outsideNoReturn:Array<String>,
			annotatedPure:Array<String>, purityTables:Null<PurityTables>,
			moduleOrder:Array<String>,
			entryModule:String, aliasUniverseDigest:String, nativeAbiTarget:String, nativeOrder:Array<String>,
			demandRoots:String, typeDescriptors:Array<StoredTypeDescriptor>, anonymousTypes:Array<TypedAnonymous>,
			lifetimeGroups:Array<String>) {
		this.present = present;
		this.classes = classes;
		this.enums = enums;
		this.aliases = aliases;
		this.pure = pure;
		this.noReturn = noReturn;
		this.outsidePure = outsidePure;
		this.outsideNoReturn = outsideNoReturn;
		this.annotatedPure = annotatedPure;
		this.purityTables = purityTables;
		this.moduleOrder = moduleOrder;
		this.entryModule = entryModule;
		this.aliasUniverseDigest = aliasUniverseDigest;
		this.nativeAbiTarget = nativeAbiTarget;
		this.nativeOrder = nativeOrder;
		this.demandRoots = demandRoots;
		this.typeDescriptors = typeDescriptors;
		this.anonymousTypes = anonymousTypes;
		this.lifetimeGroups = lifetimeGroups;
	}

	public static function of(declarations:Null<TypedDeclarations>, state:Null<SessionState>):StoredDeclarations {
		if (declarations == null)
			return new StoredDeclarations(false, [], [], [], [], [], [], [], [], null, [], "", "", "", [], "", [], [],
				[]);
		var keys = [for (key in declarations.genericOwnerAliases.keys()) key], aliases:Array<String> = [];
		keys.sort(Reflect.compare);
		for (key in keys) {
			aliases.push(key);
			aliases.push(declarations.genericOwnerAliases.get(key) ?? "");
		}
		// By name: a build makes specializations in the order they are asked for, which another build of the same program may not.
		var classes = [
			for (entry in declarations.classes)
				if (entry.specializationOrigin != null
				|| compiler.compilation.ModuleFunctionEdges.generatedTypeName(entry.name)) entry
		],
			enums = [for (entry in declarations.enums) if (entry.specializationOrigin != null) entry];
		var tables = state == null ? null : state.purity.currentTables();
		var pure = state == null ? [] : state.purity.sortedPureKeys(),
			noReturn = state == null ? [] : state.purity.sortedNoReturnKeys(),
			outside = state == null ? {pure: [], noReturn: []} : state.purity.sortedOutsideKeys(),
			annotatedPure = state == null ? [] : state.purity.sortedAnnotatedPureKeys(),
			moduleOrder = state == null ? [] : state.lastBuild.moduleOrder,
			entryModule = state == null ? "" : state.lastBuild.entryModule,
			aliasUniverseDigest = state == null ? "" : state.lastBuild.aliasUniverseDigest,
			nativeAbiTarget = state == null ? "" : state.lastBuild.nativeAbiTarget,
			nativeOrder = [for (entry in declarations.natives) entry.name],
			demandRoots = state == null ? "" : state.lastBuild.demandRoots,
			typeDescriptors = state == null ? [] : state.lastBuild.typeDescriptors;
		var anonymousTypes:Array<TypedAnonymous> = [];
		if (state != null && state.lastBuild.anonymousTypes.length > 0) {
			var inModules:Map<String, Bool> = [];
			for (module in state.modules) {
				var structures = module.structures();
				if (structures != null)
					for (unitName in module.units.all.keys()) {
						var list = structures.get(unitName);
						if (list != null)
							for (s in list)
								inModules.set(s.name, true);
					}
			}
			for (s in state.lastBuild.anonymousTypes)
				if (!inModules.exists(s.name))
					anonymousTypes.push(s);
			anonymousTypes.sort((left, right) -> Reflect.compare(left.name, right.name));
		}
		var lifetimeGroups:Array<String> = [];
		if (state != null) {
			var groupKeys = [for (key in state.lifetimeGroups.keys()) key];
			groupKeys.sort(Reflect.compare);
			for (key in groupKeys) {
				lifetimeGroups.push(key);
				lifetimeGroups.push(state.lifetimeGroups.get(key) ?? "");
			}
		}
		return new StoredDeclarations(true, classes, enums, aliases, pure, noReturn, outside.pure, outside.noReturn,
			annotatedPure,
			tables, moduleOrder,
			entryModule, aliasUniverseDigest, nativeAbiTarget, nativeOrder, demandRoots, typeDescriptors,
			anonymousTypes, lifetimeGroups);
	}

	/**
	 * What a compilation unit keeps of a build's declarations: the generated classes and enums its code names, with the types that
	 * name them, and the answers of purity inference its code read. The rest belongs to other units or to the program alone, and
	 * kept with every unit would make each as large as the program.
	 */
	public static function ofUnit(declarations:Null<TypedDeclarations>, state:SessionState,
			selection:UnitSelector.UnitSelection):StoredDeclarations {
		var whole = of(declarations, state), named = selection.generatedTypes, aliases:Array<String> = [];
		for (index in 0...whole.aliases.length >> 1)
			if (named.exists(whole.aliases[index * 2 + 1])) {
				aliases.push(whole.aliases[index * 2]);
				aliases.push(whole.aliases[index * 2 + 1]);
			}
		var facts = state.declarationFacts,
			inUnit = (module:String) -> selection.modules.exists(module),
			pure = facts.namesRead(Purity, inUnit),
			noReturn = facts.namesRead(NoReturn, inUnit);
		function kept(names:Array<String>, read:Map<String, Bool>):Array<String>
			return [for (name in names) if (read.exists(name)) name];
		return new StoredDeclarations(whole.present, [for (entry in whole.classes) if (named.exists(entry.name)) entry],
			[for (entry in whole.enums) if (named.exists(entry.name)) entry], aliases, kept(whole.pure, pure),
			kept(whole.noReturn, noReturn), [], [], kept(whole.annotatedPure, pure), null, [], "", "", "", [], "", [],
			[], []);
	}

	static function sameArray(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i] != right[i])
				return false;
		return true;
	}

	public function same(other:Null<StoredDeclarations>):Bool {
		if (other == null || other.present != present || other.classes.length != classes.length
			|| other.enums.length != enums.length || other.aliases.length != aliases.length
			|| other.entryModule != entryModule || other.aliasUniverseDigest != aliasUniverseDigest
			|| other.nativeAbiTarget != nativeAbiTarget || other.demandRoots != demandRoots
			|| other.typeDescriptors.length != typeDescriptors.length
			|| other.anonymousTypes.length != anonymousTypes.length || !sameArray(pure, other.pure)
			|| !sameArray(noReturn, other.noReturn) || !sameArray(outsidePure, other.outsidePure)
			|| !sameArray(outsideNoReturn, other.outsideNoReturn) || !sameArray(annotatedPure, other.annotatedPure)
			|| PurityInference.differentIndexes(purityTables, other.purityTables) != null
			|| !sameArray(moduleOrder, other.moduleOrder)
			|| !sameArray(nativeOrder, other.nativeOrder) || !sameArray(lifetimeGroups, other.lifetimeGroups))
			return false;
		for (index in 0...classes.length)
			if (other.classes[index] != classes[index])
				return false;
		for (index in 0...enums.length)
			if (other.enums[index].name != enums[index].name)
				return false;
		for (index in 0...aliases.length)
			if (other.aliases[index] != aliases[index])
				return false;
		for (index in 0...typeDescriptors.length) {
			var a = typeDescriptors[index], b = other.typeDescriptors[index];
			if (a.name != b.name || a.base != b.base || a.runtimeKind != b.runtimeKind
				|| a.runtimeArity != b.runtimeArity || !sameArray(a.ownInstanceFields, b.ownInstanceFields)
				|| !sameArray(a.classFields, b.classFields) || !sameArray(a.cases, b.cases))
				return false;
		}
		for (index in 0...anonymousTypes.length)
			if (other.anonymousTypes[index].name != anonymousTypes[index].name)
				return false;
		return true;
	}
}

/** The declarations of several compilation units taken together (`StoredDeclarations.ofUnit`). */
class MergedDeclarations {
	final classes:Array<TypedClass> = [];
	final enums:Array<TypedEnum> = [];
	final aliases:Map<String, String> = [];
	final held:Map<String, Bool> = [];

	public final pure:Array<String> = [];
	public final noReturn:Array<String> = [];
	public final annotatedPure:Array<String> = [];

	public function new() {}

	/** Adds `part`. Units whose code names the same generated type hold it alike: it is made of its origin and arguments alone. */
	public function add(part:RestoredDeclarations):Void {
		for (entry in part.declarations.classes)
			if (first(entry.name))
				classes.push(entry);
		for (entry in part.declarations.enums)
			if (first(entry.name))
				enums.push(entry);
		for (signature => owner in part.declarations.genericOwnerAliases)
			aliases.set(signature, owner);
		for (name in part.pure)
			pure.push(name);
		for (name in part.noReturn)
			noReturn.push(name);
		for (name in part.annotatedPure)
			annotatedPure.push(name);
	}

	function first(name:String):Bool {
		if (held.exists(name))
			return false;
		held.set(name, true);
		return true;
	}

	/** Ordered by name, as one build's are (`StoredDeclarations.of`). */
	public function declarations():TypedDeclarations {
		classes.sort((left, right) -> Reflect.compare(left.name, right.name));
		enums.sort((left, right) -> Reflect.compare(left.name, right.name));
		return new TypedDeclarations(classes, enums, [], [], aliases);
	}
}

/**
 * What parsing a module told the session beyond its outline, kept in the module's record so a module restored without parsing has
 * it too: the defines its conditional compilation read (`Compiler.configure` renders the module again when one changes), the files
 * `@:embed` read with their digests (`Compiler.refreshInputs`), and the declarations that say `@:noWarning`.
 */
@:access(compiler.WarningRule.WarningSuppressions)
class StoredParse {
	public final conditionalDefines:Array<String>;
	public final embeddedInputs:Array<compiler.core.EmbeddedText.EmbeddedInput>;
	public final warningSuppressions:Null<compiler.WarningRule.WarningSuppressions>;

	function new(conditionalDefines:Array<String>, embeddedInputs:Array<compiler.core.EmbeddedText.EmbeddedInput>,
			warningSuppressions:Null<compiler.WarningRule.WarningSuppressions>) {
		this.conditionalDefines = conditionalDefines;
		this.embeddedInputs = embeddedInputs;
		this.warningSuppressions = warningSuppressions;
	}

	public static function write(output:QueryStoreWriter, state:ModuleState):Void {
		output.count(state.conditionalDefines.length);
		for (name in state.conditionalDefines)
			output.text(name);
		output.count(state.embeddedInputs.length);
		for (input in state.embeddedInputs) {
			output.text(input.path);
			output.text(input.digest);
		}
		var suppressions = state.warningSuppressions;
		output.flag(suppressions != null);
		if (suppressions == null)
			return;
		@:privateAccess {
			output.count(suppressions.starts.length);
			for (index in 0...suppressions.starts.length) {
				output.count(suppressions.starts[index]);
				output.count(suppressions.ends[index]);
				var listed = suppressions.names[index];
				output.flag(listed != null);
				if (listed != null) {
					output.count(listed.length);
					for (name in listed)
						output.text(name);
				}
			}
		}
	}

	public static function read(input:QueryStoreReader):StoredParse {
		var conditionalDefines = [for (_ in 0...input.count()) input.text()];
		var embeddedInputs:Array<compiler.core.EmbeddedText.EmbeddedInput> = [for (_ in 0...input.count()) {
			var path = input.text();
			{
				path: path, digest: input.text()
			};
		}];
		var suppressions:Null<compiler.WarningRule.WarningSuppressions> = null;
		if (input.flag()) @:privateAccess {
			var read = new compiler.WarningRule.WarningSuppressions();
			for (_ in 0...input.count()) {
				read.starts.push(input.count());
				read.ends.push(input.count());
				read.names.push(input.flag() ? [for (_ in 0...input.count()) input.text()] : null);
			}
			suppressions = read;
		}
		return new StoredParse(conditionalDefines, embeddedInputs, suppressions);
	}

	/** Whether a file `@:embed` read holds other text now: what was typed from the record embedded the text it held then. */
	public function embeddedChanged():Bool {
		for (input in embeddedInputs)
			if (compiler.core.EmbeddedText.changed(input))
				return true;
		return false;
	}

	/** Gives `module`, restored without parsing, what its parse would have set. */
	public function applyTo(module:ModuleState):Void {
		module.conditionalDefines = conditionalDefines.copy();
		module.embeddedInputs = embeddedInputs.copy();
		module.warningSuppressions = warningSuppressions;
	}
}
