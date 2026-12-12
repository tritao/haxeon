package compiler.ir.passes.nullability;

import compiler.core.InternalError;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.IrTypeTools;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;

/**
 * Generated IR's operations on a place in an optional value field (ADR 0003 layer 4), and their resolution (layer 6). A field of
 * a nullable value class is stored inline: a presence flag and the value's fields flattened into slots of the owner, read and
 * written whole by helpers, all of which `IrOptionalFieldStorage` plans. The generator names none of that. It names the place:
 * the field and the path of value fields inside it (`[field, ...path]`), on the owner, which a call takes as the class that
 * declares the field:
 *
 * - `FieldGet` of `present` and `FieldGet`/`FieldSet` of `value`: whether the value at the place is there, and a value that is not
 *   a value object at the place;
 * - calls of `getName` and `setName` (the owner, and for a write the value): a value object at the place, read or written whole;
 * - calls of `callName` (the owner and the arguments): a method of the value object at the place, called on the place itself;
 * - calls of `copyName` (the target owner, then the source owner): one optional field's value copied to another.
 *
 * Per function (`IrFunctionPass`), this stage, right after the target lowering, gives each operation but the copy the slot or
 * helper `IrOptionalFieldStorage` names for it, as the passes between here and that stage read those; a read whole of a value
 * that is there reads the declared type at the place (`UNWRAPPED`). The copy is the storage stage's own and stays until it.
 * With `--verify-ir`, generated IR names no optional field slot or helper (`IrVerifier.verifyTargetFree`), and the verifier
 * rejects an operation its stage left.
 */
@:nullSafety(Strict)
class IrOptionalFieldPlaces extends IrFunctionPass {
	public static inline final STAGE = "optional-field-places";

	static inline final PREFIX = "$optional-place:";
	static inline final PRESENT = "$optional-place:present:";
	static inline final VALUE = "$optional-place:value:";
	static inline final GET = "$optional-place:get:";
	static inline final SET = "$optional-place:set:";
	static inline final CALL = "$optional-place:call:";
	static inline final COPY = "$optional-place:copy:";

	/**
	 * The fact of a read whole of a place, by its declaring class, its `[field, ...path]` and the type it reads: 1 when the place
	 * declares a nullable value read as present (the getter that unwraps it), else 0.
	 */
	static inline final UNWRAPPED = 0;

	final index:IrProgramIndex;
	final objects:Map<String, IrObject>;

	public function new(index:IrProgramIndex) {
		this.index = index;
		objects = index.objectsByName();
	}

	/** The `FieldGet` symbol of whether the value at the place of `field` and `path` is there. */
	public static function present(field:String, path:Array<String>):String
		return PRESENT + place(field, path);

	/** The `FieldGet` and `FieldSet` symbol of a value that is not a value object at the place of `field` and `path`. */
	public static function value(field:String, path:Array<String>):String
		return VALUE + place(field, path);

	/** The call reading the value object at the place of `field` and `path` whole, from the owner. */
	public static function getName(field:String, path:Array<String>):String
		return GET + place(field, path);

	/** The call writing a value object at the place of `field` and `path` whole, from the owner and the value. */
	public static function setName(field:String, path:Array<String>):String
		return SET + place(field, path);

	/** The call of `method` on the value object at the place of `field` and `path`, from the owner and the arguments. */
	public static function callName(field:String, method:String, path:Array<String>):String
		return CALL + haxe.Json.stringify([field, method].concat(path));

	/** The copy of `sourceOwner`'s optional field `sourceField` to `targetOwner`'s `targetField`, from the target and the source. */
	public static function copyName(targetOwner:String, targetField:String, sourceOwner:String,
			sourceField:String):String
		return COPY + haxe.Json.stringify([targetOwner, targetField, sourceOwner, sourceField]);

	public static function isCopyName(name:String):Bool
		return StringTools.startsWith(name, COPY);

	/** The target owner, target field, source owner and source field a copy named `name` names. */
	public static function copyFields(name:String):Array<String>
		return haxe.Json.parse(name.substr(COPY.length));

	/** Whether `name` names an operation on an optional field's place, which its stage resolves. */
	public static inline function isLogicalOperation(name:String):Bool
		return StringTools.startsWith(name, PREFIX);

	static function place(field:String, path:Array<String>):String
		return haxe.Json.stringify([field].concat(path));

	override public function rewrites():Null<Array<IrOpcode>>
		return [IrOpcode.Call, IrOpcode.FieldGet, IrOpcode.FieldSet];

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool
		return stage.sameObjects(index.objects());

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	override public function fact(kind:Int, key:String):Int {
		var split = key.indexOf("\n"),
			parts:Array<String> = haxe.Json.parse(key.substr(0, split));
		return switch declaredType(parts[0], parts[1], parts.slice(2)) {
			case Nullable(Obj(name)) if (IrTypeIdentity.text(Obj(name)) == key.substr(split + 1)): 1;
			default: 0;
		};
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var body = fn.encodedBody();
		if (!names(body))
			return fn;
		var edited = body.forEditing(IrBodyBuilder.worker());
		resolve(edited, reader);
		return IrFunction.ofOwnedBody(edited);
	}

	/** Whether a row of `body` names a place this stage resolves. */
	static function names(body:IrBody):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call, IrOpcode.FieldGet, IrOpcode.FieldSet:
						var name = body.symbol(row).name;
						if (isLogicalOperation(name) && !isCopyName(name))
							return true;
					default:
				}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	/** Gives each place operation of `body`, in place, the slot or helper it is. */
	static function resolve(body:IrBody, reader:IrFactReader):Void {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call, IrOpcode.FieldGet, IrOpcode.FieldSet:
						var name = body.symbol(row).name;
						if (isLogicalOperation(name) && !isCopyName(name))
							body.setAux(row, IrSymbol.of(resolved(body, row, name, reader)).id);
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	/** The slot or helper the place operation `name` of row `row` is. */
	static function resolved(body:IrBody, row:Int, name:String, reader:IrFactReader):String {
		if (body.opcode(row) != IrOpcode.Call) {
			var presence = StringTools.startsWith(name, PRESENT), parts = components(name, presence ? PRESENT : VALUE);
			return IrInlineValueLayout.slotName(parts[0], parts.slice(1), presence);
		}
		var owner = switch body.valueType(body.operand(row, 0)) {
			case Obj(declaring): declaring;
			default: throw new InternalError('The owner of the optional field place "$name" is no class');
		};
		if (StringTools.startsWith(name, GET))
			return getter(owner, components(name, GET), body.valueType(body.output(row)), reader);
		if (StringTools.startsWith(name, SET)) {
			var parts = components(name, SET);
			return IrOptionalFieldStorage.placeSetterName(owner, parts[0], parts.slice(1));
		}
		var parts = components(name, CALL);
		return IrOptionalFieldStorage.placeMethodName(owner, parts[0], parts.slice(2), parts[1]);
	}

	/** The getter that reads the place of `parts` (`[field, ...path]`) in `owner` whole as `type`. */
	static function getter(owner:String, parts:Array<String>, type:IrType, reader:IrFactReader):String {
		var path = parts.slice(1);
		return path.length > 0
			&& reader.read(UNWRAPPED, haxe.Json.stringify([owner].concat(parts)) + "\n" + IrTypeIdentity.text(type))
			== 1
			? IrOptionalFieldStorage.placeUnwrappedGetterName(owner, parts[0],
			path) : IrOptionalFieldStorage.placeGetterName(owner, parts[0], path);
	}

	static function components(name:String, prefix:String):Array<String> {
		if (!StringTools.startsWith(name, prefix))
			throw new InternalError('Unknown optional field place operation "$name"');
		return haxe.Json.parse(name.substr(prefix.length));
	}

	/** The type `owner` declares its `field` of, and the value fields along `path` inside it, of. */
	function declaredType(owner:String, field:String, path:Array<String>):IrType {
		var type = fieldType(owner, field);
		for (part in path)
			type = switch type {
				case Obj(name), Nullable(Obj(name)): fieldType(name, part);
				default: throw new InternalError('Invalid optional field place path at "$part"');
			};
		return type;
	}

	function fieldType(owner:String, field:String):IrType {
		var object = objects.get(owner);
		if (object != null)
			for (candidate in object.fields)
				if (candidate.name == field)
					return IrTypeTools.valueType(candidate.type);
		throw new InternalError('Missing optional field place "$owner.$field"');
	}
}
