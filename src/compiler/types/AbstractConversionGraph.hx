package compiler.types;

import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.semantic.SemanticSignature;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;

/** How a value becomes another type by an abstract's implicit conversion (`AbstractConversionGraph.route`). */
enum AbstractConversionRoute {
	/** The expected abstract's `@:from` function `name`, called with the value converted to its `argument`. */
	FromFunction(name:String, argument:CompilerType);

	/** A type the expected abstract is declared `from`: the value converted to `declared` is the abstract. */
	FromType(declared:CompilerType);

	/** The value's abstract's `@:to` method `method`, whose `result` converts to the expected type. */
	ToFunction(method:String, result:CompilerType);

	/** A type the value's abstract is declared `to`: the abstract is a `declared`, which converts to the expected type. */
	ToType(declared:CompilerType);
}

private typedef ConversionEdge = {
	final source:String;
	final target:String;
}

/** Indexed direct conversions plus declaration-time validation for future-safe chaining. */
class AbstractConversionGraph {
	final declarations:DeclarationIndex;
	final fromEdges:Array<ConversionEdge> = [];
	final toEdges:Array<ConversionEdge> = [];
	final spans:Map<String, compiler.core.Source.SourceSpan> = [];

	public function new(declarations:DeclarationIndex, shouldValidate:Bool) {
		this.declarations = declarations;

		if (shouldValidate) {
			validate();
		}
	}

	public function validate():Void {
		// Module-local indexes are incomplete until dependency discovery finishes.
		fromEdges.truncate(0);
		toEdges.truncate(0);
		spans.clear();
		for (name in declarations.abstractNames()) {
			var decl = declarations.abstractDeclaration(name);
			if (decl == null)
				throw new InternalError('Abstract declaration "$name" disappeared during conversion indexing');
			var substitutions = abstractSubstitutions(decl.name, decl.typeParameters),
				owner = abstractNode(decl.name, [for (index in 0...decl.typeParameters.length) '$' + '$index']);
			spans.set(owner, decl.span);
			for (type in decl.fromTypes)
				fromEdges.push({
					source: node(declarations.resolve(type, decl.span, substitutions), decl.name, decl.typeParameters),
					target: owner
				});
			for (type in decl.toTypes)
				toEdges.push({
					source: owner,
					target: node(declarations.resolve(type, decl.span, substitutions), decl.name, decl.typeParameters)
				});
			for (method in decl.methods) {
				var metadata = method.metadata;
				if (metadata == null)
					continue;
				for (entry in metadata)
					switch entry.name {
						case "from" if (method.isStatic && method.arguments.length == 1):
							fromEdges.push({
								source: node(declarations.resolve(method.arguments[0].type, method.span, substitutions),
									decl.name, decl.typeParameters),
								target: owner
							});
						case "to" if (!method.isStatic && method.arguments.length == 0):
							toEdges.push({
								source: owner,
								target: node(declarations.types.resultType(method, substitutions), decl.name,
									decl.typeParameters)
							});
						default:
					}
			}
		}
		validateDirection("from", fromEdges);
		validateDirection("to", toEdges);
	}

	public function allows(actual:CompilerType, expected:CompilerType):Bool
		return route(actual, expected) != null;

	/**
	 * How a value of `actual` becomes an `expected` by an abstract's implicit conversion, as Haxe casts it: through the expected
	 * abstract's `from` conversions, else the actual abstract's `to` conversions. Of each, a `@:from` or `@:to` function first, one
	 * whose type is the value's before one the value unifies with, then a `from` or `to` type. Null when there is none.
	 *
	 * The value meets a conversion's type as Haxe unifies it there: the same type, or, when the other side of the conversion is
	 * not itself an abstract (Haxe's core types and classes are not), Int as a Float and a class as its base class or interface.
	 * So `var r:Root = 81` converts through `from Float`, but one abstract never through another.
	 */
	public function route(actual:CompilerType, expected:CompilerType):Null<AbstractConversionRoute> {
		var from = switch expected {
			case TAbstract(name, arguments, _): routeFrom(actual, name, arguments);
			default: null;
		};
		return from != null ? from : switch actual {
			case TAbstract(name, arguments, _): routeTo(name, arguments, expected);
			default: null;
		};
	}

	/** The representation is an expected source only when a type-level `from` explicitly accepts it. */
	public function expectedRepresentation(expected:CompilerType):Null<CompilerType> {
		return switch expected {
			case TAbstract(name, arguments, representation):
				switch routeFrom(representation, name, arguments) {
					case FromType(declared) if (TypeRelations.equals(declared, representation)): representation;
					default: null;
				}
			default: null;
		};
	}

	function routeFrom(actual:CompilerType, id:DeclarationId,
			arguments:Array<CompilerType>):Null<AbstractConversionRoute> {
		var decl = declarations.abstractDeclarationById(id.symbol);
		if (decl == null)
			return null;
		var substitutions = appliedSubstitutions(decl.typeParameters, arguments),
			transitive = !isAbstract(actual),
			widenedMethod:Null<AbstractConversionRoute> = null;
		for (method in decl.methods)
			if (method.isStatic && method.arguments.length == 1 && hasMetadata(method, "from")) {
				var argument = declarations.resolve(method.arguments[0].type, method.span, substitutions);
				if (TypeRelations.equals(actual, argument))
					return FromFunction(id.name + "." + method.name, argument);
				if (widenedMethod == null && acceptsFrom(actual, argument, transitive))
					widenedMethod = FromFunction(id.name + "." + method.name, argument);
			}
		if (widenedMethod != null)
			return widenedMethod;
		var widenedType:Null<AbstractConversionRoute> = null;
		for (type in decl.fromTypes) {
			var declared = declarations.resolve(type, decl.span, substitutions);
			if (TypeRelations.equals(actual, declared))
				return FromType(declared);
			if (widenedType == null && acceptsFrom(actual, declared, transitive))
				widenedType = FromType(declared);
		}
		return widenedType;
	}

	function routeTo(id:DeclarationId, arguments:Array<CompilerType>,
			expected:CompilerType):Null<AbstractConversionRoute> {
		var decl = declarations.abstractDeclarationById(id.symbol);
		if (decl == null)
			return null;
		var substitutions = appliedSubstitutions(decl.typeParameters, arguments),
			transitive = !isAbstract(expected),
			widenedMethod:Null<AbstractConversionRoute> = null;
		for (method in decl.methods)
			if (!method.isStatic && method.arguments.length == 0 && hasMetadata(method, "to")) {
				var result = declarations.types.resultType(method, substitutions);
				if (TypeRelations.equals(result, expected))
					return ToFunction(method.name, result);
				if (widenedMethod == null && transitive && widens(result, expected))
					widenedMethod = ToFunction(method.name, result);
			}
		if (widenedMethod != null)
			return widenedMethod;
		var widenedType:Null<AbstractConversionRoute> = null;
		for (type in decl.toTypes) {
			var declared = declarations.resolve(type, decl.span, substitutions);
			if (TypeRelations.equals(declared, expected))
				return ToType(declared);
			if (widenedType == null && transitive && widens(declared, expected))
				widenedType = ToType(declared);
		}
		return widenedType;
	}

	/** Whether a value of `actual` converts to a `from` / `@:from` parameter of `target`. */
	function acceptsFrom(actual:CompilerType, target:CompilerType, transitive:Bool):Bool
		return (target.match(TDynamic) && convertsToDynamic(actual))
			|| (transitive && widens(actual, target));

	static function convertsToDynamic(actual:CompilerType):Bool
		return switch actual {
			case TVoid, TNever, TNull: false;
			default: true;
		};

	/** Whether a value of `actual` widens to `target`: Int as a Float or a class as its base. */
	function widens(actual:CompilerType, target:CompilerType):Bool
		return (actual.match(TInt) && target.match(TFloat)) || (isNominal(actual) && isNominal(target)
			&& declarations.inheritance.reaches(actual, target));

	static function isAbstract(type:CompilerType):Bool
		return type.match(TAbstract(_, _, _));

	static function isNominal(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class | NominalKind.Interface, _, _): true;
			default: false;
		};

	static function hasMetadata(method:compiler.syntax.Ast.AstFunction, name:String):Bool {
		var metadata = method.metadata;
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == name)
					return true;
		return false;
	}

	function validateDirection(direction:String, edges:Array<ConversionEdge>):Void {
		var adjacency:Map<String, Array<String>> = [];
		for (edge in edges) {
			var targets = adjacency.get(edge.source);
			if (targets == null) {
				targets = [];
				adjacency.set(edge.source, targets);
			}
			targets.push(edge.target);
		}
		for (targets in adjacency)
			targets.sort(Reflect.compare);
		var sources = [for (source in adjacency.keys()) source];
		sources.sort(Reflect.compare);
		var visiting:Map<String, Bool> = [], visited:Map<String, Bool> = [];
		for (source in sources)
			visit(direction, source, adjacency, visiting, visited);
		for (source in sources) {
			var paths:Map<String, Int> = [];
			countPaths(source, adjacency, paths);
			for (target => count in paths)
				if (target != source && count > 1)
					fail('Ambiguous $direction conversion paths from "${display(source)}" to "${display(target)}"',
						source);
		}
	}

	function visit(direction:String, current:String, adjacency:Map<String, Array<String>>, visiting:Map<String, Bool>,
			visited:Map<String, Bool>):Void {
		if (visiting.exists(current))
			fail('Cyclic $direction conversion involving "${display(current)}"', current);
		if (visited.exists(current))
			return;
		visiting.set(current, true);
		var targets = adjacency.get(current);
		if (targets != null)
			for (target in targets)
				visit(direction, target, adjacency, visiting, visited);
		visiting.remove(current);
		visited.set(current, true);
	}

	static function countPaths(current:String, adjacency:Map<String, Array<String>>, paths:Map<String, Int>):Void {
		var targets = adjacency.get(current);
		if (targets == null)
			return;
		for (target in targets) {
			var count = paths.get(target) ?? 0;
			if (count < 2) {
				paths.set(target, count + 1);
				countPaths(target, adjacency, paths);
			}
		}
	}

	static function abstractSubstitutions(owner:String, parameters:Array<String>):Map<String, CompilerType>
		return [for (parameter in parameters) parameter => TTypeParameter(DeclarationId.of(owner), parameter)];

	static function appliedSubstitutions(parameters:Array<String>,
			arguments:Array<CompilerType>):Map<String, CompilerType> {
		if (parameters.length == 0)
			return DeclarationIndex.NO_SUBSTITUTIONS;
		var result:Map<String, CompilerType> = [];
		for (index in 0...parameters.length)
			result.set(parameters[index], arguments[index]);
		return result;
	}

	static function node(type:CompilerType, owner:String, parameters:Array<String>):String
		return switch type {
			case TAbstract(name, arguments, _): abstractNode(name.name,
				[for (argument in arguments) normalizedType(argument, owner, parameters)]);
			default: "type:" + normalizedType(type, owner, parameters);
		};

	static function abstractNode(name:String, arguments:Array<String>):String
		return "abstract:" + name + (arguments.length == 0 ? "" : '<${arguments.join(",")}>');

	static function normalizedType(type:CompilerType, owner:String, parameters:Array<String>):String {
		var result = SemanticSignature.type(type);
		for (index in 0...parameters.length)
			result = StringTools.replace(result, 'type-parameter:$owner:${parameters[index]}', '$' + '$index');
		return result;
	}

	static function display(node:String):String {
		var separator = node.indexOf(":");
		return separator < 0 ? node : node.substring(separator + 1);
	}

	function fail(message:String, node:String):Void {
		var span = spans.get(node);
		if (span == null) {
			var names = [for (name in declarations.abstractNames()) name];
			names.sort(Reflect.compare);
			if (names.length == 0)
				throw new InternalError(message);
			var name = names[0];
			var declaration = declarations.abstractDeclaration(name);
			if (declaration == null)
				throw new InternalError(message);
			span = declaration.span;
		}
		throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER, message, span));
	}
}
