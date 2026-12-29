package compiler.types.typing.enums;

import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.typing.TypingSession;

enum EnumDependencyKind {
	ValueLayout;
	BoxedDescriptor;
}

private typedef PayloadDependencyNode = {
	final key:String;
	final name:String;
	final parameters:Array<String>;
	final payloads:Array<CompilerType>;
	final used:Map<String, Bool>;
}

/**
 * Finite declaration dependencies; inline size and boxed descriptor completion are distinct relations. A node's answer reads only
 * the declarations its payloads reach, so each question solves the part of the program its root reaches, once per session: a build
 * that asks about a few enums reads a few declarations, not every enum and value class of the program.
 */
class EnumRecursion {
	final session:TypingSession;
	final kind:EnumDependencyKind;
	final nodes:Map<String, PayloadDependencyNode> = [];
	final edges:Map<String, Map<String, Bool>> = [];
	final results:Map<String, Bool> = [];
	final nonRegularResults:Map<String, Bool> = [];

	/** By key, the keys its declaration's payloads mention, which solving it looked up (`solve`): none for a name with no node. */
	final mentionsOf:Map<String, Array<String>> = [];

	/** By root, the declarations its answer is made of (`reached`). */
	final reachedBy:Map<String, Array<String>> = [];

	var changed = false;

	public function new(session:TypingSession, kind:EnumDependencyKind = ValueLayout) {
		this.session = session;
		this.kind = kind;
	}

	public function isRecursive(name:String):Bool {
		var root = "enum:" + name, known = results.get(name);
		if (known == null) {
			solve(root);
			known = reaches(root, root, []);
			results.set(name, known);
		}
		// The answer is made of the declarations the enum's payloads reach, whichever unit asked first: each asker reads them.
		var recorder = session.declarations.reads;
		if (recorder != null)
			for (key in reached(root)) {
				var split = key.splitOnce(":"), declaration = split == null ? key : split.after;
				recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Shape, declaration);
				if (nodes.exists(key))
					recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Members, declaration);
			}
		return known;
	}

	/**
	 * The keys `root`'s answer looked up, `root` among them: an enum or value class's node reads its declaration's shape and
	 * members, and a name that is neither (a class held by reference) its shape, which says it is not.
	 */
	function reached(root:String):Array<String> {
		var known = reachedBy.get(root);
		if (known != null)
			return known;
		var found:Array<String> = [], seen:Map<String, Bool> = [root => true], pending = [root];
		while (pending.length > 0) {
			var key = pending.pop();
			if (key == null)
				continue;
			found.push(key);
			var mentioned = mentionsOf.get(key);
			if (mentioned != null)
				for (next in mentioned)
					if (!seen.exists(next)) {
						seen.set(next, true);
						pending.push(next);
					}
		}
		reachedBy.set(root, found);
		return found;
	}

	/**
	 * Whether `name` participates in non-regular (polymorphic) recursion, where a type parameter grows inside a type
	 * constructor along a cycle back to itself (e.g. `E<T> -> E<Array<T>>`, `A<T> -> B<Array<T>> -> A<Array<T>>`).
	 * Regular recursive generic enums (`Tree<T> -> Tree<T>`, `A<T> -> B<T> -> A<T>`) have a finite specialization graph
	 * and return `false`.
	 */
	public function isNonRegularRecursive(name:String):Bool {
		// Record the declaration dependencies for every caller, even on a cache hit.
		if (!isRecursive(name))
			return false;
		var known = nonRegularResults.get(name);
		if (known != null)
			return known;
		var root = "enum:" + name,
			rootNode = nodes.get(root);
		if (rootNode == null || rootNode.parameters.length == 0) {
			nonRegularResults.set(name, false);
			return false;
		}
		var reachableNodes:Array<PayloadDependencyNode> = [],
			seenNodes:Map<String, Bool> = [root => true],
			queue = [root];
		while (queue.length > 0) {
			var currentKey = queue.pop();
			if (currentKey == null)
				continue;
			var node = nodes.get(currentKey);
			if (node != null)
				reachableNodes.push(node);
			var deps = edges.get(currentKey);
			if (deps != null)
				for (next in deps.keys())
					if (!seenNodes.exists(next)) {
						seenNodes.set(next, true);
						queue.push(next);
					}
		}
		// Build directed parameter edges `(nodeKey\u0001param) -> (targetKey\u0001targetParam, grows:Bool)`.
		var paramEdges:Map<String, Array<{target:String, grows:Bool}>> = [];
		function addParamEdge(from:String, to:String, grows:Bool):Void {
			var list = paramEdges.get(from);
			if (list == null) {
				list = [];
				paramEdges.set(from, list);
			}
			for (existing in list)
				if (existing.target == to) {
					if (grows && !existing.grows)
						list.push({target: to, grows: true});
					return;
				}
			list.push({target: to, grows: grows});
		}
		function collectParams(type:CompilerType, ownerName:String, out:Map<String, Bool>):Void
			switch type {
				case TTypeParameter(owner, param) if (owner.name == ownerName):
					out.set(param, true);
				case TInstance(_, _, arguments):
					for (argument in arguments)
						collectParams(argument, ownerName, out);
				case TAbstract(_, arguments, representation):
					for (argument in arguments)
						collectParams(argument, ownerName, out);
					collectParams(representation, ownerName, out);
				case TNullable(element), TArray(element), TIterator(element):
					collectParams(element, ownerName, out);
				case TMap(key, value), TKeyPath(key, value, _):
					collectParams(key, ownerName, out);
					collectParams(value, ownerName, out);
				case TFunction(arguments, result, _):
					for (argument in arguments)
						collectParams(argument, ownerName, out);
					collectParams(result, ownerName, out);
				case TAnonymous(_, fields):
					for (field in fields)
						collectParams(field.type, ownerName, out);
				default:
			}
		function scanType(type:CompilerType, current:PayloadDependencyNode):Void
			switch type {
				case TInstance(nominalKind, targetName, arguments):
					var targetKey = (nominalKind == NominalKind.Enum ? "enum:" : "value:") + targetName.name;
					var target = nominalKind == NominalKind.Enum || nominalKind == NominalKind.Class
						? nodes.get(targetKey) : null;
					if (target != null) {
						for (index in 0...arguments.length) {
							if (index >= target.parameters.length)
								continue;
							var argument = arguments[index],
								toVertex = targetKey + "\u0001" + target.parameters[index];
							switch argument {
								case TTypeParameter(owner, param) if (owner.name == current.name):
									addParamEdge(current.key + "\u0001" + param, toVertex, false);
								default:
									var mentioned:Map<String, Bool> = [];
									collectParams(argument, current.name, mentioned);
									for (param in mentioned.keys())
										addParamEdge(current.key + "\u0001" + param, toVertex, true);
							}
							scanType(argument, current);
						}
					} else if (kind == BoxedDescriptor) {
						for (argument in arguments)
							scanType(argument, current);
					}
				case TAbstract(_, _, representation), TNullable(representation):
					scanType(representation, current);
				case TArray(element), TIterator(element) if (kind == BoxedDescriptor):
					scanType(element, current);
				case TMap(key, value), TKeyPath(key, value, _) if (kind == BoxedDescriptor):
					scanType(key, current);
					scanType(value, current);
				case TFunction(arguments, result, _) if (kind == BoxedDescriptor):
					for (argument in arguments)
						scanType(argument, current);
					scanType(result, current);
				case TAnonymous(_, fields) if (kind == BoxedDescriptor):
					for (field in fields)
						scanType(field.type, current);
				default:
			}
		for (node in reachableNodes)
			for (payload in node.payloads)
				scanType(payload, node);
		// Non-regular iff some `(root, p)` reaches itself via a path with at least one `grows == true` edge.
		var nonRegular = false;
		for (param in rootNode.parameters) {
			var start = root + "\u0001" + param,
				seenPlain:Map<String, Bool> = [],
				seenGrown:Map<String, Bool> = [],
				pending:Array<{vertex:String, grew:Bool}> = [{vertex: start, grew: false}];
			while (pending.length > 0) {
				var state = pending.pop();
				if (state == null)
					break;
				var outs = paramEdges.get(state.vertex);
				if (outs == null)
					continue;
				for (edge in outs) {
					var nextGrew = state.grew || edge.grows;
					if (edge.target == start && nextGrew) {
						nonRegular = true;
						break;
					}
					var seen = nextGrew ? seenGrown : seenPlain;
					if (!seen.exists(edge.target)) {
						seen.set(edge.target, true);
						pending.push({vertex: edge.target, grew: nextGrew});
					}
				}
				if (nonRegular)
					break;
			}
			if (nonRegular)
				break;
		}
		nonRegularResults.set(name, nonRegular);
		return nonRegular;
	}

	/**
	 * Solves `root` and every node it reaches that no earlier question solved. A solved node's closure is solved, so its parameters'
	 * uses are final and the new nodes' fixpoint reads them as they are.
	 */
	function solve(root:String):Void {
		if (edges.exists(root))
			return;
		var added:Array<PayloadDependencyNode> = [], pending = [root], queued:Map<String, Bool> = [root => true];
		while (pending.length > 0) {
			var nextKey = pending.pop();
			if (nextKey == null)
				continue;
			var node = makeNode(nextKey), mentioned:Array<String> = [];
			mentionsOf.set(nextKey, mentioned);
			if (node == null)
				continue;
			nodes.set(node.key, node);
			added.push(node);
			for (payload in node.payloads)
				mentions(payload, mentioned);
			for (key in mentioned)
				if (!queued.exists(key) && !edges.exists(key)) {
					queued.set(key, true);
					pending.push(key);
				}
		}
		// A generic wrapper exposes only the arguments which reach a stored payload.
		// Solve that finite relation first: E<E<Rec<T>>> must not stop at the second E,
		// while a phantom argument must not make a parent recursive through a boxed child.
		do {
			changed = false;
			for (node in added) for (payload in node.payloads) visit(payload, node, null);
		} while (changed);
		for (node in added) {
			var dependencies:Map<String, Bool> = [];
			for (payload in node.payloads) visit(payload, node, dependencies);
			edges.set(node.key, dependencies);
		}
	}

	/** The node of `key` ("enum:" or "value:" and a declaration's name), or null when no enum or value class has the name. */
	function makeNode(key:String):Null<PayloadDependencyNode> {
		if (StringTools.startsWith(key, "enum:")) {
			var declaration = session.enumDecls.entry(key.removePrefix("enum:"));
			if (declaration == null) return null;
			var arguments = [for (parameter in declaration.typeParameters)
				TTypeParameter(DeclarationId.of(declaration.name), parameter)];
			var instance = TInstance(NominalKind.Enum, DeclarationId.of(declaration.name), arguments);
			return node(key, declaration.name, declaration.typeParameters,
				[for (constructor in declaration.cases) for (parameter in constructor.params)
				session.representation.enumParameterType(declaration.typeParameters, parameter, instance)]);
		}
		var declaration = session.classDecls.entry(key.removePrefix("value:"));
		if (declaration == null) return null;
		var arguments = [for (parameter in declaration.typeParameters)
			TTypeParameter(DeclarationId.of(declaration.name), parameter)];
		if (!session.relations.isValueClass(TInstance(NominalKind.Class, DeclarationId.of(declaration.name),
			arguments))) return null;
		var substitutions = session.representation.typeParameterSubstitutions(declaration.typeParameters,
			arguments);
		var payloads = [for (field in declaration.fields) if (!field.isStatic)
			session.declarations.types.fieldType(declaration.name, field, substitutions)];
		var base = declaration.base;
		if (base != null) payloads.push(session.representation.semanticType(base, declaration.span, substitutions));
		return node(key, declaration.name, declaration.typeParameters, payloads);
	}

	static function node(key:String, name:String, parameters:Array<String>,
			payloads:Array<CompilerType>):PayloadDependencyNode
		return {key: key, name: name, parameters: parameters, payloads: payloads, used: []};

	/** Adds to `into` the key of every node `visit` can reach through `type`, whatever the arguments' uses turn out to be. */
	function mentions(type:CompilerType, into:Array<String>):Void switch type {
		case TInstance(kind, name, arguments):
			if (kind == NominalKind.Enum || kind == NominalKind.Class)
				into.push((kind == NominalKind.Enum ? "enum:" : "value:") + name.name);
			for (argument in arguments) mentions(argument, into);
		case TAbstract(_, _, representation), TNullable(representation):
			mentions(representation, into);
		case TArray(element), TIterator(element) if (kind == BoxedDescriptor):
			mentions(element, into);
		case TMap(key, value), TKeyPath(key, value, _) if (kind == BoxedDescriptor):
			mentions(key, into);
			mentions(value, into);
		case TFunction(arguments, result, _) if (kind == BoxedDescriptor):
			for (argument in arguments) mentions(argument, into);
			mentions(result, into);
		default:
	};

	function visit(type:CompilerType, current:PayloadDependencyNode,
			dependencies:Null<Map<String, Bool>>):Void switch type {
		case TTypeParameter(owner, parameter) if (owner.name == current.name):
			if (!current.used.exists(parameter)) {
				current.used.set(parameter, true);
				changed = true;
			}
		case TInstance(kind, name, arguments):
			var key = (kind == NominalKind.Enum ? "enum:" : "value:") + name.name;
			var node = kind == NominalKind.Enum || kind == NominalKind.Class ? nodes.get(key) : null;
			if (node != null) {
				if (dependencies != null) dependencies.set(key, true);
				for (index in 0...arguments.length)
					if (index < node.parameters.length
						&& node.used.exists(node.parameters[index])) visit(arguments[index], current, dependencies);
			}
		case TAbstract(_, _, representation), TNullable(representation):
			visit(representation, current, dependencies);
		case TArray(element), TIterator(element) if (kind == BoxedDescriptor):
			visit(element, current, dependencies);
		case TMap(key, value), TKeyPath(key, value, _) if (kind == BoxedDescriptor):
			visit(key, current, dependencies);
			visit(value, current, dependencies);
		case TFunction(arguments, result, _) if (kind == BoxedDescriptor):
			for (argument in arguments) visit(argument, current, dependencies);
			visit(result, current, dependencies);
		// Containers, closures, key paths, managed classes and anonymous records are
		// reference leaves. Only containment by value can make an inline layout recursive.
		default:
	};

	function reaches(root:String, current:String, seen:Map<String, Bool>):Bool {
		if (seen.exists(current)) return false;
		seen.set(current, true);
		var dependencies = edges.get(current);
		if (dependencies != null) for (next in dependencies.keys())
			if (next == root || reaches(root, next, seen)) return true;
		return false;
	}
}
