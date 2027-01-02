package compiler.ir.passes.nullability;

import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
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
 * Per function (`IrFunctionPass`), this stage runs right before `IrOptionalFieldStorage` and gives each operation but the copy
 * the slot or helper `IrOptionalFieldStorage` names for it; a read whole of a value that is there reads the declared type at the
 * place (`UNWRAPPED`). Intervening passes (`IrTypeAwareWalk`, `IrOptionalScalarFlow`, `IrStaticNullChecks`) read the logical
 * place operations directly. The copy is the storage stage's own and stays until it. With `--verify-ir`, generated IR names no
 * optional field slot or helper (`IrVerifier.verifyTargetFree`), and the verifier rejects an operation its stage left.
 */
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
	final objects:IrObjectTable;

	public function new(index:IrProgramIndex) {
		this.index = index;
		objects = IrObjectTable.ofIndex(index);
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
		return CALL + JsonText.strings([field, method].concat(path));

	/** The copy of `sourceOwner`'s optional field `sourceField` to `targetOwner`'s `targetField`, from the target and the source. */
	public static function copyName(targetOwner:String, targetField:String, sourceOwner:String,
			sourceField:String):String
		return COPY + JsonText.strings([targetOwner, targetField, sourceOwner, sourceField]);

	/** Whether `name` names an operation on an optional field's place, which its stage resolves. */
	public static inline function isLogicalOperation(name:String):Bool
		return name.startsWith(PREFIX);

	static function place(field:String, path:Array<String>):String
		return JsonText.strings([field].concat(path));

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

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool
		return stage.sameObjects(index.objects());

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	override public function fact(kind:Int, key:String):Int {
		var pair = key.splitOnce("\n") ?? {before: "", after: key},
			parts = JsonValues.stringItems(JsonValues.parse(pair.before));
		return switch declaredType(parts[0], parts[1], parts.slice(2)) {
			case Nullable(Obj(nameSym)) if (IrTypeIdentity.text(Obj(nameSym)) == pair.after): 1;
			default: 0;
		};
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var body = fn.encodedBody();
		if (!names(body))
			return fn;
		var workerBuilder = IrBodyBuilder.worker(),
			edit = IrBodyEdit.open(body, workerBuilder);
		resolve(edit.acquire(workerBuilder), reader);
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take());
	}

	/** Whether `body` has a row naming an optional field place this stage resolves. */
	static function names(body:IrBody):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call, IrOpcode.FieldGet, IrOpcode.FieldSet:
						switch body.symbol(row).request {
							case OptionalPlace(Copy(_, _, _, _)):
							case OptionalPlace(_):
								return true;
							default:
						}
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
						var sym = body.symbol(row);
						switch sym.request {
							case OptionalPlace(Copy(_, _, _, _)):
							case OptionalPlace(op):
								body.setAux(row, IrSymbol.of(resolved(body, row, sym.name, op, reader)).id);
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	/** The slot or helper the place operation `op` of row `row` is. */
	static function resolved(body:IrBody, row:Int, name:String, op:compiler.ir.IrCallRequest.IrOptionalPlaceOp,
			reader:IrFactReader):String {
		if (body.opcode(row) != IrOpcode.Call) {
			return switch op {
				case Present(field, path): IrInlineValueLayout.slotName(field, path, true);
				case Value(field, path): IrInlineValueLayout.slotName(field, path, false);
				default: throw new InternalError('Unknown optional field place operation "$name"');
			};
		}
		var owner = switch body.valueType(body.operand(row, 0)) {
			case Obj(declaringSym): var declaring = declaringSym.name();
				declaring;
			default: throw new InternalError('The owner of the optional field place "$name" is no class');
		};
		return switch op {
			case Get(field, path): getter(owner, field, path, body.valueType(body.output(row)), reader);
			case Set(field, path): IrOptionalFieldStorage.placeSetterName(owner, field, path);
			case Call(field, method, path): IrOptionalFieldStorage.placeMethodName(owner, field, path, method);
			default: throw new InternalError('Unknown optional field place operation "$name"');
		};
	}

	/** The getter that reads the place of `field` and `path` in `owner` whole as `type`. */
	static function getter(owner:String, field:String, path:Array<String>, type:IrType, reader:IrFactReader):String {
		return (path.length > 0
			&& reader.read(UNWRAPPED,
			JsonText.strings([owner, field].concat(path)) + "\n" + IrTypeIdentity.text(type))
			== 1)
			? IrOptionalFieldStorage.placeUnwrappedGetterName(owner, field,
			path) : IrOptionalFieldStorage.placeGetterName(owner, field, path);
	}

	/** The type `owner` declares its `field` of, and the value fields along `path` inside it, of. */
	function declaredType(owner:String, field:String, path:Array<String>):IrType {
		var type = fieldType(owner, field);
		for (part in path)
			type = switch type {
				case Obj(nameSym), Nullable(Obj(nameSym)): var name = nameSym.name();
					fieldType(name, part);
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
