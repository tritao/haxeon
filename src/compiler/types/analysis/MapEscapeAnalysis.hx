package compiler.types.analysis;

import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.types.analysis.BindingWalker.BindingKind;

/**
 * Finds local maps that nothing else can reach.
 *
 * A call may remove an entry from any map it can reach, so flow facts about map entries do not survive calls. A local
 * map created in this function that is only ever used as the operand of map operations cannot be reached from a
 * callee, so its facts are unaffected by calls. Anything else disqualifies its declaration: a reassignment, or any use
 * other than as a map operand. A lambda, which may run at any time, may only use operations that cannot remove an
 * entry. Declarations are told apart by `BindingWalker`, so the same name in a sibling block, or shadowed by a loop or
 * lambda variable, is a different map.
 */
class MapEscapeAnalysis {
	public static final MAP_OPERATIONS = [
		"get",
		"set",
		"exists",
		"remove",
		"clear",
		"keys",
		"keyArray",
		"valueArray",
		"size",
		"reserve",
		"iterator",
		"keyValueIterator",
		"copy"
	];

	public static function analyze(arguments:Array<AstArgument>, body:Array<AstStatement>):MapPrivacy
		return fromResolution(BodyResolution.of(arguments, body), arguments);

	/**
	 * The same, read from a body's resolved names (`BodyResolution`) instead of walking it; `arguments` are the parameters of
	 * the copy of the function being typed.
	 */
	public static function fromResolution(resolution:BodyResolution, arguments:Array<AstArgument>):MapPrivacy {
		// The declarations of new maps. Most bodies make none, and then there is nothing to follow.
		var count = resolution.declarationIdentities.length,
			fresh:Null<Array<Int>> = null;
		var colBody = resolution.columnarBody,
			colInits = resolution.declarationInitializerIds;
		for (id in 0...count) {
			if (resolution.declarationKinds[id] != BindingKind.Local)
				continue;
			var made = false;
			if (colBody != null && colInits != null && colInits[id] != AstExprId.NONE) {
				var initId = colInits[id];
				made = createsMapColumnar(colBody, initId)
					|| isEmptyLiteralOfMapColumnar(resolution.declarationType(id, arguments), colBody, initId);
			} else {
				var initializer = resolution.treeInitializerAt(id);
				made = initializer != null
					&& (createsMap(initializer)
					|| isEmptyLiteralOfMap(resolution.declarationType(id, arguments), initializer));
			}
			if (made) {
				if (fresh == null)
					fresh = [id];
				else
					fresh.push(id);
			}
		}
		if (fresh == null)
			return MapPrivacy.none;
		var escaped = [for (_ in 0...count) false],
			operandDeclarations:Array<Int> = [],
			operandPositions:Array<Int> = [];
		for (index in 0...resolution.length) {
			var declaration = resolution.declarations[index];
			if (declaration < 0)
				continue;
			var insideLambda = resolution.lambdaDepthAt(index) > 0;
			switch resolution.referenceAt(index) {
				case Use, Write, Callee:
					escaped[declaration] = true;
				case MemberCall:
					var method = resolution.detailAt(index) ?? "";
					if (method.contains(".") || !MAP_OPERATIONS.contains(method)
						|| (insideLambda && removesEntries(method)))
						escaped[declaration] = true;
					else {
						operandDeclarations.push(declaration);
						operandPositions.push(resolution.positions[index]);
					}
				case Receiver:
					if (insideLambda && removesEntries(resolution.detailAt(index) ?? ""))
						escaped[declaration] = true;
					else {
						operandDeclarations.push(declaration);
						operandPositions.push(resolution.positions[index]);
					}
				case PlaceWrite, PathSet:
			}
		}
		// By identity, as the walk decided: declarations that share one are one.
		var freshKeys:Map<Int, Bool> = [], escapedKeys:Map<Int, Bool> = [];
		for (id in fresh)
			freshKeys.set(resolution.declarationIdentities[id], true);
		for (id in 0...count) {
			if (escaped[id])
				escapedKeys.set(resolution.declarationIdentities[id], true);
		}
		var operandUses:Map<Int, Array<Int>> = [];
		for (key in freshKeys.keys())
			if (!escapedKeys.exists(key))
				operandUses.set(key, []);
		for (use in 0...operandDeclarations.length) {
			var uses = operandUses.get(resolution.declarationIdentities[operandDeclarations[use]]);
			if (uses != null)
				uses.push(operandPositions[use]);
		}
		return new MapPrivacy(operandUses);
	}

	static function removesEntries(operation:String):Bool
		return operation == "remove" || operation == "clear";

	static function isEmptyLiteralOfMapColumnar(declared:Null<AstType>, body:AstBody, initId:AstExprId):Bool
		return body.exprKindAt(initId) == KArrayLiteral && body.exprArg1At(initId) == 0 && (switch declared {
			case MapType(_, _): true;
			default: false;
		});

	static function createsMapColumnar(body:AstBody, initId:AstExprId):Bool
		return switch body.exprKindAt(initId) {
			case KNewMap | KMapLiteral: true;
			case KNew | KNewGeneric: body.strings[body.exprArg0At(initId)] == "Map";
			default: false;
		};

	/** `var m:Map<K, V> = [];` is an empty map, not an array. */
	static function isEmptyLiteralOfMap(declared:Null<AstType>, initializer:AstExpression):Bool
		return switch initializer {
			case ArrayLiteral(values, _) if (values.length == 0): switch declared {
					case MapType(_, _): true;
					default: false;
				};
			default: false;
		};

	static function createsMap(initializer:AstExpression):Bool
		return switch initializer {
			case NewMap(_, _, _), MapLiteral(_, _): true;
			case New("Map", _, _), NewGeneric("Map", _, _, _): true;
			default: false;
		};
}
