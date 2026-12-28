package compiler.types.typing;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedCapture;
import compiler.types.TypedAst.TypedCaptureSource;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;

/** The step of an `async` body with its frame laid out (`AsyncFrame.layOut`). */
typedef LaidOutStep = {
	final body:TypedBody;
	final captures:Array<TypedCapture>;
	final cells:Map<String, String>;

	/** The names the fields of captures were given instead of their own. */
	final renamed:Map<String, String>;
}

/**
 * Lays out what the step of an `async` body captures as fields of its task (`std.async.AsyncTask`), which the environment of its
 * closure extends. The step is typed and checked with each of the body's locals in a one-element array (`AsyncSlot`), which a
 * closure within the body can share. One that no closure does is the step's alone: it becomes a field, which the step reads and
 * writes as its own, and no array is made.
 */
class AsyncFrame extends TypedTypeMap {
	/** The slots that may be fields. Laying the step out finds which of them it uses as an array too, and drops those. */
	final slots:Map<String, Bool>;

	final renamed:Map<String, String>;

	function new(slots:Map<String, Bool>, renamed:Map<String, String>) {
		super(type -> type);
		this.slots = slots;
		this.renamed = renamed;
	}

	/**
	 * Lays out `body`, which it releases. `cells` has the cell of each capture held in one, by field, `taken` the fields the task
	 * has already, and `isStruct` tells the values that are kept in place.
	 */
	public static function layOut(body:TypedBody, captures:Array<TypedCapture>, cells:Map<String, String>,
			taken:Map<String, Bool>, isStruct:CompilerType->Bool):LaidOutStep {
		var slots:Map<String, Bool> = [], renamed:Map<String, String> = [];
		for (capture in captures) {
			var element = elementType(capture);
			if (element != null && !cells.exists(capture.field) && !isStruct(element))
				slots.set(capture.field, true);
			if (taken.exists(capture.field))
				renamed.set(capture.field, capture.field + "$");
		}
		// The first pass only finds the slots used as arrays.
		new AsyncFrame(slots, renamed).rewriteBody(body).release();
		var made = new AsyncFrame(slots, renamed).rewriteBody(body);
		body.release();
		return {body: made,
			captures: [for (capture in captures) {
				var element = slots.exists(capture.field) ? elementType(capture) : null;
				{
					field: renamed.get(capture.field) ?? capture.field,
					local: capture.local,
					type: capture.type,
					storageType: element ?? capture.storageType,
					source: element == null ? capture.source : CaptureUnset
				};
			}],
				cells: [for (field => cell in cells) renamed.get(field) ?? field => cell],
				renamed: renamed};
	}

	static function elementType(capture:TypedCapture):Null<CompilerType>
		return capture.local.asyncSlot == null ? null : switch capture.source {
			case CaptureLocal(_): switch Monomorphs.follow(capture.storageType) {
					case TArray(element): element;
					default: null;
				}
			default: null;
		};

	/** The field that the slot `id` reads becomes, or null when `id` reads none. */
	function slotField(src:TypedBody, id:TypedExprId):Null<String> {
		if (src.exprKindAt(id) != KCaptured)
			return null;
		var name = src.strings[src.exprArg0At(id)];
		return slots.exists(name) ? field(name) : null;
	}

	/** As `slotField`, for the element `index` of the slot `id` reads: a slot has just the one. */
	function elementField(src:TypedBody, id:TypedExprId, index:TypedExprId):Null<String>
		return src.exprKindAt(index) == KIntLiteral && src.exprArg0At(index) == 0 ? slotField(src, id) : null;

	inline function field(name:String):String
		return renamed.get(name) ?? name;

	override function rewriteStmt(src:TypedBody, id:TypedStmtId, dst:TypedBodyBuilder):TypedStmtId {
		switch src.stmtKindAt(id) {
			case SIndexAssign:
				var name = elementField(src, src.stmtArg0At(id), src.stmtArg1At(id));
				if (name != null)
					return dst.emitCapturedAssignId(name, rewriteExpr(src, src.stmtArg2At(id), dst),
						src.decodeStmtSpan(id));
			case SCapturedAssign:
				return dst.emitCapturedAssignId(field(src.strings[src.stmtArg0At(id)]),
					rewriteExpr(src, src.stmtArg1At(id), dst), src.decodeStmtSpan(id));
			case SCapturedIncrement:
				return dst.emitCapturedIncrement(field(src.strings[src.stmtArg0At(id)]),
					src.types[src.stmtArg1At(id)], src.stmtArg2At(id), src.decodeStmtSpan(id));
			default:
		}
		return super.rewriteStmt(src, id, dst);
	}

	override function rewriteExpr(src:TypedBody, id:TypedExprId, dst:TypedBodyBuilder):TypedExprId {
		switch src.exprKindAt(id) {
			case KIndex:
				var array:TypedExprId = src.exprArg0At(id), name = elementField(src, array, src.exprArg1At(id));
				if (name != null) {
					var type = src.types[src.exprTypeAt(id)],
						read = dst.emitCaptured(name, type, src.decodeExprSpan(id), src.exprStableFlowAt(id));
					switch Monomorphs.follow(src.types[src.exprTypeAt(array)]) {
						case TArray(element): dst.attachExprExtra(read, TypedExprId.NONE, element);
						default:
					}
					return read;
				}
			case KPostfixIndex:
				var name = elementField(src, src.exprArg0At(id), src.exprArg1At(id));
				if (name != null)
					return dst.emitPostfixCapturedId(name, src.exprAuxAt(id), src.types[src.exprTypeAt(id)],
						src.decodeExprSpan(id));
			case KCaptured:
				var name = src.strings[src.exprArg0At(id)];
				// Read as an array.
				slots.remove(name);
				if (renamed.exists(name)) {
					var read = dst.emitCaptured(field(name), src.types[src.exprTypeAt(id)], src.decodeExprSpan(id),
						src.exprStableFlowAt(id)),
						storage = src.exprStorageTypeAt(id);
					if (storage != null)
						dst.attachExprExtra(read, TypedExprId.NONE, storage);
					return read;
				}
			case KPostfixCaptured:
				return dst.emitPostfixCapturedId(field(src.strings[src.exprArg0At(id)]), src.exprArg1At(id),
					src.types[src.exprTypeAt(id)], src.decodeExprSpan(id));
			default:
		}
		return super.rewriteExpr(src, id, dst);
	}

	override function capturedField(name:String):String {
		slots.remove(name);
		return field(name);
	}
}
