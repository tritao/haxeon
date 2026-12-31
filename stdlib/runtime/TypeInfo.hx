package runtime;

import std.collections.ReadonlyArray;
import std.text.StringBuilder;
import std.thread.Mutex;

/*
 * How a program makes what `typeInfo<T>()` gives. The compiler describes each type asked for as a constant table
 * (`TypeInfoGenerator`, which documents its cells) and calls `of` with it; the descriptor is made from the table the first time
 * and kept.
 */

/** What `typeInfo<T>()` gives: a struct or a legacy C record as declared. Every caller gets the same one, so its lists are read-only. */
typedef TypeInfo = {
	final version:Int;
	final name:String;
	final type:String;

	/** How the source declares it: `struct`, `class` or `native-value`. */
	final sourceKind:String;

	final interfaces:ReadonlyArray<String>;
	final flat:Bool;
	final portable:Bool;
	final size:Null<Int>;
	final alignment:Null<Int>;
	final annotations:ReadonlyArray<String>;
	final annotationValues:ReadonlyArray<TypeInfoAnnotation>;
	final fields:ReadonlyArray<TypeInfoNode>;
	final arguments:ReadonlyArray<TypeInfoNode>;
	final hash:String;
}

/** A field of a described record, or one of the types a type is made of. */
typedef TypeInfoNode = {
	final name:String;
	final type:String;
	final flat:Bool;
	final portable:Bool;
	final size:Null<Int>;
	final alignment:Null<Int>;
	final offset:Null<Int>;

	/** Null for a field without a constant default; a default of null is `{type: "Null", value: null}`. */
	final defaultValue:Null<TypeInfoDefault>;

	/**
	 * Whether the field has an initializer, so it may be left out where a record is read. A default written with literals and
	 * operators (`3 + 4`) is in `defaultValue`; any other (`[]`, a call) is null there, and only the record's constructor or
	 * decoder computes it.
	 */
	final hasDefault:Bool;

	final annotations:ReadonlyArray<String>;
	final annotationValues:ReadonlyArray<TypeInfoAnnotation>;
	final fields:ReadonlyArray<TypeInfoNode>;
	final arguments:ReadonlyArray<TypeInfoNode>;

	/** Whether this is a record the node is inside, whose fields are not described again: `recordFields` has them. */
	final recursive:Bool;

	/** Physical quantity metadata for `abstract(Float)` types declaring `unit` members; null otherwise. */
	final quantity:Null<TypeInfoQuantity>;

	/** Allowed string values for closed `enum X:String` and closed `enum abstract X(String)` types; null otherwise. */
	final ?enumValues:Null<ReadonlyArray<String>>;

	/** Doc comment prose for a field or nested type declaration; null when absent. */
	final ?doc:Null<String>;
}

/** Physical quantity metadata emitted for `abstract(Float)` types declaring `unit` members. */
typedef TypeInfoQuantity = {
	final dimension:String;
	final canonicalUnit:String;
}

/** The constant a field starts as, and its type: `Int`, `Float`, `String`, `Bool` or `Null`. */
typedef TypeInfoDefault = {
	final type:String;
	final value:Dynamic;
}

/** A declared annotation of a record or a field, with every argument, defaults included. */
typedef TypeInfoAnnotation = {
	final name:String;
	final arguments:ReadonlyArray<TypeInfoAnnotationArgument>;
}

/** One argument of an annotation, a constant of the type its declaration gives. */
typedef TypeInfoAnnotationArgument = {
	final name:String;
	final type:String;
	final value:Dynamic;
}

/** The descriptors made so far, by content hash, which an edit of a running program's type changes. */
@:threadSafe
private class Made {
	public static final lock = new Mutex();
	public static final descriptors:Map<String, TypeInfo> = [];
}

/**
 * The fields of each record `info` describes, by the `type` of a node that is one, `info.type` included. A record that holds
 * itself is described once: a `recursive` node has no `fields` of its own, and these are them.
 */
function recordFields(info:TypeInfo):Map<String, ReadonlyArray<TypeInfoNode>> {
	final records:Map<String, ReadonlyArray<TypeInfoNode>> = [info.type => info.fields];
	final pending = [for (node in info.fields) node];
	for (node in info.arguments)
		pending.push(node);
	var next = 0;
	while (next < pending.length) {
		final node = pending[next++];
		for (argument in node.arguments)
			pending.push(argument);
		if (node.fields.length > 0 && !records.exists(node.type)) {
			records.set(node.type, node.fields);
			for (field in node.fields)
				pending.push(field);
		}
	}
	return records;
}

/** The descriptor `table` describes, whose content hash is `hash`. */
function of(hash:String, table:String):TypeInfo {
	Made.lock.acquire();
	defer Made.lock.release();
	final known = Made.descriptors.get(hash);
	if (known != null)
		return known;
	final made = new TypeTable(table).descriptor(hash);
	Made.descriptors.set(hash, made);
	return made;
}

/** What a type is wherever it is used: all of a node but its name and what its field adds. */
private class TypeShape {
	public final type:String;
	public final flat:Bool;
	public final portable:Bool;
	public final size:Null<Int>;
	public final alignment:Null<Int>;
	public final fields:Array<TypeInfoNode>;
	public final arguments:Array<TypeInfoNode>;
	public final recursive:Bool;
	public final quantity:Null<TypeInfoQuantity>;
	public final enumValues:Null<Array<String>>;
	public final annotations:Array<String>;
	public final annotationValues:Array<TypeInfoAnnotation>;
	public final doc:Null<String>;

	public function new(type:String, layout:Int, size:Null<Int>, alignment:Null<Int>, fields:Array<TypeInfoNode>,
			arguments:Array<TypeInfoNode>, recursive:Bool, quantity:Null<TypeInfoQuantity>,
			enumValues:Null<Array<String>>, annotations:Array<String>, annotationValues:Array<TypeInfoAnnotation>,
			doc:Null<String>) {
		this.type = type;
		flat = layout & 1 != 0;
		portable = layout & 2 != 0;
		this.size = size;
		this.alignment = alignment;
		this.fields = fields;
		this.arguments = arguments;
		this.recursive = recursive;
		this.quantity = quantity;
		this.enumValues = enumValues;
		this.annotations = annotations;
		this.annotationValues = annotationValues;
		this.doc = doc;
	}
}

private class TypeTable {
	final rows:Array<String>;

	/** The types already made that come back to no record, which are the same wherever they are used. */
	final shapes:Map<Int, TypeShape> = [];

	/** The rows of the records being described. */
	final enclosing:Array<Int> = [];

	/** Whether the type being made came back to an enclosing record. */
	var recurred = false;

	/** Whether this table uses the extended row encoding (`t2`) carrying enumValues, type annotations, and doc prose. */
	var extended = false;

	public function new(table:String)
		rows = table.split("\n");

	public function descriptor(hash:String):TypeInfo {
		final row = new TableRow(rows[0]);
		final version = row.integer();
		final name = row.text();
		final sourceKind = row.text();
		final shapeIndex = row.integer();
		final interfaces = row.texts();
		final annotations = row.texts();
		final annotationValues = row.annotations();
		extended = row.hasMore() && row.text() == "t2";
		final shape = shapeOf(shapeIndex);
		return {
			version: version,
			name: name,
			type: shape.type,
			sourceKind: sourceKind,
			interfaces: interfaces,
			flat: shape.flat,
			portable: shape.portable,
			size: shape.size,
			alignment: shape.alignment,
			annotations: annotations,
			annotationValues: annotationValues,
			fields: shape.fields,
			arguments: shape.arguments,
			hash: hash
		};
	}

	function shapeOf(index:Int):TypeShape {
		final known = shapes.get(index);
		if (known != null)
			return known;
		final outer = recurred;
		recurred = false;
		final row = new TableRow(rows[index]);
		final type = row.text();
		final layout = row.integer();
		final size = row.optionalInteger();
		final alignment = row.optionalInteger();
		final record = row.optionalInteger();
		final quantity = row.quantity();
		final enumValues = extended ? row.optionalTexts() : null;
		final typeAnnotations = extended ? row.texts() : [];
		final typeAnnotationValues = extended ? row.annotations() : [];
		final typeDoc = extended ? row.optionalText() : null;
		final recursive = record != null && enclosing.contains(record);
		var fields:Array<TypeInfoNode> = [];
		if (recursive)
			recurred = true;
		else if (record != null) {
			enclosing.push(record);
			fields = nodes(new TableRow(rows[record]), true);
			enclosing.pop();
		}
		final shape = new TypeShape(type, layout, size, alignment, fields, nodes(row, false), recursive, quantity,
			enumValues, typeAnnotations, typeAnnotationValues, typeDoc);
		if (!recurred)
			shapes.set(index, shape);
		recurred = recurred || outer;
		return shape;
	}

	/** The nodes `row` lists: a record's fields, or a type's arguments, which carry the type's own annotations and doc. */
	function nodes(row:TableRow, ofRecord:Bool):Array<TypeInfoNode>
		return [for (_ in 0...row.integer()) {
			final name = row.text();
			final shape = shapeOf(row.integer());
			final offset = ofRecord ? row.optionalInteger() : null;
			final initializer = ofRecord ? row.cell() : "";
			final node:TypeInfoNode = {
				name: name,
				type: shape.type,
				flat: shape.flat,
				portable: shape.portable,
				size: shape.size,
				alignment: shape.alignment,
				offset: offset,
				defaultValue: TableRow.defaultValue(initializer),
				hasDefault: initializer != "",
				annotations: ofRecord ? row.texts() : shape.annotations,
				annotationValues: ofRecord ? row.annotations() : shape.annotationValues,
				fields: shape.fields,
				arguments: shape.arguments,
				recursive: shape.recursive,
				quantity: shape.quantity,
				enumValues: shape.enumValues,
				doc: ofRecord ? (extended ? row.optionalText() : null) : shape.doc
			};
			node;
		}];
}

/** Reads the cells of one row in order. */
private class TableRow {
	final cells:Array<String>;
	var at = 0;

	public function new(row:String)
		cells = row.split("|");

	/** The next cell as written: a number, or text with its escapes. */
	public inline function cell():String
		return cells[at++];

	public inline function hasMore():Bool
		return at < cells.length;

	public function text():String
		return unescaped(cell());

	public function integer():Int
		return Int.parse(cell()).unwrap();

	public function optionalInteger():Null<Int> {
		final value = cell();
		return value == "" ? null : Int.parse(value).unwrap();
	}

	public function quantity():Null<TypeInfoQuantity> {
		final dimension = text();
		final canonicalUnit = text();
		return dimension == "" ? null : {dimension: dimension, canonicalUnit: canonicalUnit};
	}

	public function optionalText():Null<String> {
		final value = text();
		return value == "" ? null : value;
	}

	public function optionalTexts():Null<Array<String>> {
		final count = integer();
		return count == 0 ? null : [for (_ in 0...count) text()];
	}

	public function texts():Array<String>
		return [for (_ in 0...integer()) text()];

	public function annotations():Array<TypeInfoAnnotation>
		return [for (_ in 0...integer()) {
			final annotation:TypeInfoAnnotation = {name: text(),
				arguments: [for (_ in 0...integer()) {
					final argument:TypeInfoAnnotationArgument =
						{name: text(), type: text(), value: constant(cell())};
					argument;
				}]};
			annotation;
		}];

	/** The default a cell holds, null for none and for one that is not constant. */
	public static function defaultValue(value:String):Null<TypeInfoDefault> {
		return value == "" || value == "c" ? null : {type: switch value.utf8Bytes().take(1) {
			case "i": "Int";
			case "f": "Float";
			case "s": "String";
			case "b": "Bool";
			default: "Null";
		},
			value: constant(value)};
	}

	/** A constant: a letter for its type, then its value. A Float is its 64 bits, so it is exact on every target. */
	static function constant(value:String):Dynamic {
		final written = value.utf8Bytes().drop(1);
		return switch value.utf8Bytes().take(1) {
			case "i": Int.parse(written).unwrap();
			case "f": FloatBits.fromInt64(Int64.parse(written).unwrap());
			case "s": unescaped(written);
			case "b": written == "1";
			default: null;
		};
	}

	static function unescaped(value:String):String {
		final parts = value.split("\\");
		if (parts.length == 1)
			return value;
		final text = new StringBuilder();
		text.append(parts[0]);
		for (index in 1...parts.length) {
			final part = parts[index];
			text.append(switch part.utf8Bytes().take(1) {
				case "n": "\n";
				case "p": "|";
				default: "\\";
			});
			text.append(part.utf8Bytes().drop(1));
		}
		return text.toString();
	}
}
