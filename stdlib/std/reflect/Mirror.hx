package std.reflect;

/** The runtime kind of a value inspected through `Mirror`. */
enum MirrorKind {
	/** An instance of a class. */
	Class;

	/** A value of an enum, carrying the name of its active case. */
	Enum(caseName:String);

	/** An array value. */
	Array;

	/** A struct or anonymous record with named fields. */
	Object;

	/** A function or closure value. */
	Function;

	/** A scalar or string value (`Bool`, `Int`, `Float`, `Int64`, `String`). */
	Primitive;

	/** The `null` value. */
	Null;
}

/** A named field and its opaque value from a `Mirror`. */
struct MirrorField {
	/** The field's name, or positional key for arrays (`"0"`, `"1"`, ...) and enum payloads (`"arg0"`, `"arg1"`, ...). */
	public final name:String;

	/** The field's value, or `null` when absent or holding `null`. */
	public final value:Null<Any>;
}

/**
 * Read-only runtime inspection of a value.
 *
 * `Mirror.of(value)` classifies any value without exposing dynamic mutation,
 * method invocation, or global type lookup. Field values are returned as
 * `Null<Any>`, so callers narrow explicitly with `is` or `cast`.
 */
class Mirror {
	/** The runtime type name of the reflected value (for example, `"Int"`, `"String"`, `"Array"`, `"Object"`, or a class or enum path). */
	public final typeName:String;

	/** The runtime kind of the reflected value. */
	public final kind:MirrorKind;

	final subject:Dynamic;

	function new(subject:Dynamic, typeName:String, kind:MirrorKind) {
		this.subject = subject;
		this.typeName = typeName;
		this.kind = kind;
	}

	/** Creates a read-only `Mirror` for `subject`. */
	public static function of(subject:Null<Any>):Mirror {
		var raw:Dynamic = subject;
		if (raw == null)
			return new Mirror(null, "Null", MirrorKind.Null);
		if (raw is Bool)
			return new Mirror(raw, "Bool", MirrorKind.Primitive);
		if (raw is Int)
			return new Mirror(raw, "Int", MirrorKind.Primitive);
		if (raw is Float)
			return new Mirror(raw, "Float", MirrorKind.Primitive);
		if (raw is Int64)
			return new Mirror(raw, "Int64", MirrorKind.Primitive);
		if (raw is String)
			return new Mirror(raw, "String", MirrorKind.Primitive);
		if (runtime.DynamicAccess.isFunction(raw))
			return new Mirror(raw, "Function", MirrorKind.Function);
		if (raw is Array)
			return new Mirror(raw, "Array", MirrorKind.Array);
		var enumDesc = runtime.EnumOf.enumOf(raw);
		if (enumDesc != null) {
			var caseName = enumDesc.cases()[runtime.EnumOf.enumIndex(raw)];
			return new Mirror(raw, enumDesc.name, MirrorKind.Enum(caseName));
		}
		var classDesc = runtime.ClassOf.classOf(raw);
		if (classDesc != null)
			return new Mirror(raw, classDesc.name, MirrorKind.Class);
		return new Mirror(raw, "Object", MirrorKind.Object);
	}

	/**
	 * The value's fields in declaration order.
	 *
	 * Classes, structs, and anonymous records return their stored fields; enums
	 * return their payload arguments as `"arg0"`, `"arg1"`, ...; arrays return
	 * their elements as `"0"`, `"1"`, ...; primitives, functions, and `null`
	 * return an empty array.
	 */
	public function fields():Array<MirrorField>
		return switch kind {
			case Class | Object:
				var names = runtime.DynamicAccess.fields(subject);
				var result:Array<MirrorField> = [];
				for (name in names)
					result.push(new MirrorField(name, wrap(runtime.DynamicAccess.field(subject, name))));
				result;
			case Enum(_):
				var params = runtime.EnumOf.enumParameters(subject);
				var result:Array<MirrorField> = [];
				for (index in 0...params.length)
					result.push(new MirrorField('arg$index', wrap(params[index])));
				result;
			case Array:
				var array:Array<Dynamic> = cast subject;
				var result:Array<MirrorField> = [];
				for (index in 0...array.length)
					result.push(new MirrorField('$index', wrap(array[index])));
				result;
			case Function | Primitive | Null:
				[];
		};

	/** The value of the field named `name`, or `null` when no such field exists or its value is `null`. */
	public function field(name:String):Null<Any>
		return switch kind {
			case Class | Object:
				runtime.DynamicAccess.hasField(subject, name) ? wrap(runtime.DynamicAccess.field(subject, name)) : null;
			case Enum(_):
				var index = enumArgIndex(name);
				if (index < 0)
					return null;
				var params = runtime.EnumOf.enumParameters(subject);
				index < params.length ? wrap(params[index]) : null;
			case Array:
				var index = arrayElementIndex(name);
				if (index < 0)
					return null;
				var array:Array<Dynamic> = cast subject;
				index < array.length ? wrap(array[index]) : null;
			case Function | Primitive | Null:
				null;
		};

	/** Whether the reflected value has a field named `name`. */
	public function hasField(name:String):Bool
		return switch kind {
			case Class | Object:
				runtime.DynamicAccess.hasField(subject, name);
			case Enum(_):
				var index = enumArgIndex(name);
				index >= 0 && index < runtime.EnumOf.enumParameters(subject).length;
			case Array:
				var index = arrayElementIndex(name);
				if (index < 0)
					return false;
				var array:Array<Dynamic> = cast subject;
				index < array.length;
			case Function | Primitive | Null:
				false;
		};

	static inline function wrap(value:Dynamic):Null<Any>
		return value == null ? null : Any.of(value);

	static function arrayElementIndex(name:String):Int {
		if (name.isEmpty())
			return -1;
		return switch Int.parse(name) {
			case Ok(index) if (index >= 0 && '$index' == name):
				index;
			default:
				-1;
		};
	}

	static function enumArgIndex(name:String):Int {
		if (!name.startsWith("arg"))
			return -1;
		return arrayElementIndex(name.removePrefix("arg"));
	}
}
