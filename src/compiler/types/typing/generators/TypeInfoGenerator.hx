package compiler.types.typing.generators;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationData;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationValue;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorField;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.HelperNames;
import compiler.types.typing.HelperRequests;
import compiler.types.typing.HelperRequests.TypeInfoRequest;
import compiler.types.typing.TypingSession;
import runtime.ValueText;

/**
 * Makes the helper `typeInfo<T>()` calls, one for each type described: `return runtime.TypeInfo.of(hash, table)`, both constants.
 * The standard library makes the descriptor from the table and keeps it, so a program holds a type's description as data, and
 * no function of it grows with the records described.
 */
@:access(compiler.types.typing.BodyTyper)
class TypeInfoGenerator {
	public static inline final PREFIX = "$type-info:";

	/** Requests the helper describing `type` and returns its name. */
	public static function request(session:TypingSession, type:CompilerType, span:SourceSpan):String {
		var name = HelperNames.nameOf(PREFIX, type);
		session.requestHelper(TypeInfoHelper(name, {type: type, span: span}));
		return name;
	}

	/** Makes the helpers requested and not in `generated` yet. */
	public static function generate(session:TypingSession, typer:BodyTyper,
			generated:Map<String, TypedFunction>):Array<TypedFunction> {
		var requests = session.programOutput.requests.byKind().typeInfos;
		if (compiler.core.Maps.isEmpty(requests))
			return [];
		var pending = [for (name in requests.keys()) if (!generated.exists(name)) name];
		if (pending.length == 0)
			return [];
		std.Comparison.sort(pending);
		return [for (name in pending) {
			var request = requests.get(name);
			if (request == null)
				throw new InternalError('Missing type descriptor request "$name"');
			session.keptHelper(name, session.helperSpan(request.type, request.span)) ?? helper(session, typer, name,
				request);
		}];
	}

	static function helper(session:TypingSession, typer:BodyTyper, name:String, request:TypeInfoRequest):TypedFunction {
		var context = session.enterHelperBody(name, request.type, "$type-info");
		try {
			var span = session.helperSpan(request.type, request.span),
				result = typer.expressionTyper.typeInfoType(span),
				descriptor = typer.expressionTyper.requireNativeTypeDescriptor(request.type, request.span),
				b = new TypedBodyBuilder();
			session.currentContext.resolution = compiler.types.analysis.BodyResolution.empty();
			session.runtimeDependencyTracker.record(name, StdlibNames.TYPE_INFO);
			b.begin();
			var made = b.emitCall2(StdlibNames.TYPE_INFO_OF, b.emitStringLiteral(descriptor.hash, TString, span),
				b.emitStringLiteral(new TypeInfoTable().of(descriptor), TString, span), result, span),
				mark = b.markStmts();
			b.pushStmt(b.emitReturnId(made, span));
			var start = b.commitStmts(mark),
				fn:TypedFunction = {
					name: name,
					role: ProviderFunction(TString,
						ProviderOperations.detailed(ProviderOperation.TypeInfo, name.removePrefix(PREFIX))),
					origin: HelperRequests.subjectOrigin(request.type),
					originKind: Helper,
					typeArguments: null,
					owner: null,
					isStatic: true,
					isConstructor: false,
					arguments: [],
					result: result,
					body: b.finishDirect(start, 1),
					cells: [],
					cellCaptures: [],
					span: span
				};
			session.leaveBody(context);
			return fn;
		} catch (error:Exception) {
			session.leaveBody(context);
			throw error;
		}
	}
}

/**
 * Writes a descriptor as the table `runtime.TypeInfo` reads. A descriptor is a tree that holds a record again at each of its uses;
 * the table has one row for each type and one for each record's fields, which refer to each other by row number, so its size is
 * that of the declarations. Which records come back to one they are in (`recursive`) follows from the references.
 *
 * Rows are lines and cells are separated by `|`. A list is its length and then its items, and a cell for a value that may be
 * absent is empty when it is:
 *
 * - The first row: format version, name, source kind, type row, interfaces, annotation names, annotations.
 * - A type: signature, layout (1 flat, 2 portable, 3 both), size, alignment, row of the record's fields, and the types it is
 *   made of, each a name and a type row.
 * - A record: its fields, each a name, type row, offset, default value, annotation names and annotations.
 * - An annotation: name and arguments, each a name, a type and a value.
 * - A default value is a constant, `c` for one that is not constant, or empty for none.
 * - A constant is a letter for its type and then its value: `i42`, `b1`, `stext`, `n` for null and `f` for a Float, given as the
 *   Int64 of its bits. In a text, `\n`, `\p` and `\b` are a line feed, a `|` and a backslash.
 */
private class TypeInfoTable {
	final rows:Array<String> = [];
	final typeRows:Map<String, Int> = [];
	final recordRows:Map<String, Int> = [];

	public function new() {}

	public function of(descriptor:NativeTypeDescriptorData):String {
		var root = reserve(),
			descriptorType = typeRow({
				name: descriptor.name,
				type: descriptor.type,
				flat: descriptor.flat,
				portable: descriptor.portable,
				size: descriptor.size,
				alignment: descriptor.alignment,
				offset: null,
				defaultValue: null,
				annotations: [],
				annotationValues: [],
				fields: descriptor.fields,
				arguments: descriptor.arguments,
				recursive: false,
				record: descriptor.name,
				recordAnnotations: descriptor.annotations,
				recordAnnotationValues: descriptor.annotationValues
			});
		rows[root] = [
			ValueText.of(descriptor.version),
			text(descriptor.name),
			text(descriptor.sourceKind),
			ValueText.of(descriptorType)
		].concat(texts(descriptor.interfaces)).concat(texts(descriptor.annotations))
			.concat(annotations(descriptor.annotationValues)).concat(["t2"]).join("|");
		return rows.join("\n");
	}

	/** A new row, numbered before it is written: what it refers to can refer back to it. */
	function reserve():Int
		return rows.push("") - 1;

	function typeRow(node:NativeTypeDescriptorField):Int {
		var known = typeRows.get(node.type);
		if (known != null)
			return known;
		var row = reserve();
		typeRows.set(node.type, row);
		var quantity = node.quantity;
		var enumValues = node.enumValues;
		var recordAnnotations = node.recordAnnotations;
		var recordAnnotationValues = node.recordAnnotationValues;
		var recordDoc = node.recordDoc;
		var cells = [
			text(node.type),
			ValueText.of((node.flat ? 1 : 0) | (node.portable ? 2 : 0)),
			optional(node.size),
			optional(node.alignment),
			optional(recordRow(node)),
			quantity == null ? "" : text(quantity.dimension),
			quantity == null ? "" : text(quantity.canonicalUnit)
		].concat(texts(enumValues == null ? [] : enumValues))
			.concat(texts(recordAnnotations == null ? [] : recordAnnotations))
			.concat(annotations(recordAnnotationValues == null ? [] : recordAnnotationValues));
		cells.push(recordDoc == null ? "" : text(recordDoc));
		cells.push(ValueText.of(node.arguments.length));
		for (argument in node.arguments) {
			cells.push(text(argument.name));
			cells.push(ValueText.of(typeRow(argument)));
		}
		rows[row] = cells.join("|");
		return row;
	}

	/** The row of the fields of the record `node` is, null for another type. */
	function recordRow(node:NativeTypeDescriptorField):Null<Int> {
		var record = node.record;
		if (record == null)
			return null;
		var known = recordRows.get(record);
		if (known != null)
			return known;
		if (node.recursive)
			throw new InternalError('Record "$record" comes back to itself before it is described');
		var row = reserve();
		recordRows.set(record, row);
		var cells = [ValueText.of(node.fields.length)];
		for (field in node.fields) {
			var fallback = field.defaultValue;
			var doc = field.doc;
			cells = cells.concat([
				text(field.name),
				ValueText.of(typeRow(field)),
				optional(field.offset),
				fallback != null ? constant(fallback.value) : field.computedDefault == true ? "c" : ""
			]).concat(texts(field.annotations)).concat(annotations(field.annotationValues));
			cells.push(doc == null ? "" : text(doc));
		}
		rows[row] = cells.join("|");
		return row;
	}

	static function annotations(values:Array<NativeTypeAnnotationData>):Array<String> {
		var cells = [ValueText.of(values.length)];
		for (annotation in values) {
			cells.push(text(annotation.name));
			cells.push(ValueText.of(annotation.arguments.length));
			for (argument in annotation.arguments) {
				cells.push(text(argument.name));
				cells.push(text(argument.type));
				cells.push(constant(argument.value));
			}
		}
		return cells;
	}

	static function constant(value:NativeTypeAnnotationValue):String
		return switch value {
			case IntValue(value): 'i$value';
			case FloatValue(value): "f" + std.Int64.toStr(runtime.FloatBits.toInt64(value));
			case StringValue(value): "s" + text(value);
			case BoolValue(value): value ? "b1" : "b0";
			case NullValue: "n";
		};

	static function texts(values:Array<String>):Array<String>
		return [ValueText.of(values.length)].concat(values.map(text));

	static function optional(value:Null<Int>):String
		return value == null ? "" : ValueText.of(value);

	static function text(value:String):String
		return value.split("\\").join("\\b").split("\n").join("\\n").split("|").join("\\p");
}
