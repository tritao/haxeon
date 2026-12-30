package compiler.service;

import compiler.core.CancellationToken;
import compiler.semantic.SemanticIndex.SemanticSymbolId;
import compiler.service.LanguageService.CallHierarchyItem;
import compiler.service.LanguageService.CallHierarchyRelation;
import compiler.service.LanguageService.TypeHierarchyItem;
import compiler.types.DeclarationIndex.DeclarationKind;

/**
 * Call hierarchy and type hierarchy queries backed by `LanguageService`.
 */
@:allow(compiler.service)
class LanguageServiceHierarchy {
	public static function prepareCallHierarchy(service:LanguageService, path:String,
			position:Int):Null<CallHierarchyItem> {
		var context = service.semanticQuery(path, position);
		if (context == null || context.symbol == null)
			return null;
		return callHierarchyItem(service, context.symbol);
	}

	public static function incomingCalls(service:LanguageService, identity:String, revision:Int,
			?token:CancellationToken):Array<CallHierarchyRelation>
		return hierarchyCalls(service, identity, revision, true, token);

	public static function outgoingCalls(service:LanguageService, identity:String, revision:Int,
			?token:CancellationToken):Array<CallHierarchyRelation>
		return hierarchyCalls(service, identity, revision, false, token);

	public static function isCallHierarchyCurrent(service:LanguageService, identity:String, revision:Int):Bool {
		var item = callHierarchyItem(service, cast identity);
		return item != null && item.revision == revision;
	}

	public static function prepareTypeHierarchy(service:LanguageService, path:String,
			position:Int):Null<TypeHierarchyItem> {
		var context = service.semanticQuery(path, position);
		if (context == null || context.symbol == null)
			return null;
		return typeHierarchyItem(service, context.symbol);
	}

	public static function typeSupertypes(service:LanguageService, identity:String, revision:Int,
			?token:CancellationToken):Array<TypeHierarchyItem>
		return hierarchyTypes(service, identity, revision, true, token);

	public static function typeSubtypes(service:LanguageService, identity:String, revision:Int,
			?token:CancellationToken):Array<TypeHierarchyItem>
		return hierarchyTypes(service, identity, revision, false, token);

	public static function isTypeHierarchyCurrent(service:LanguageService, identity:String, revision:Int):Bool {
		var item = typeHierarchyItem(service, cast identity);
		return item != null && item.revision == revision;
	}

	public static function callHierarchyItem(service:LanguageService,
			identity:SemanticSymbolId):Null<CallHierarchyItem> {
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(identity);
		if (resolved == null)
			return null;
		var signature = service.compiler.semanticWorkspace.indexedSignature(identity),
			kind = switch resolved.symbol.kind {
				case DeclarationKind.Function: "function";
				case DeclarationKind.Class: "class";
				case DeclarationKind.Member if (signature != null): "method";
				default: return null;
			},
				documentation = service.documentationFor(resolved.state, resolved.symbol.declaration),
				detail = signature == null ? resolved.symbol.name : signature.label;
		if (documentation.markdown.length > 0)
			detail += " — " + documentation.markdown.split("\n")[0];
		return {
			identity: Std.string(identity),
			name: LanguageService.sourceName(resolved.symbol.name),
			kind: kind,
			detail: detail,
			path: resolved.state.source.path,
			span: resolved.symbol.declaration,
			revision: resolved.state.revision,
			documentation: documentation.markdown
		};
	}

	static function hierarchyCalls(service:LanguageService, identity:String, revision:Int, incoming:Bool,
			?token:CancellationToken):Array<CallHierarchyRelation> {
		service.indexLeftOutBodies(token);
		var origin = callHierarchyItem(service, cast identity),
			grouped:Map<String, CallHierarchyRelation> = [];
		if (origin == null || origin.revision != revision)
			return [];
		for (located in service.compiler.semanticWorkspace.indexedCalls(token)) {
			var edge = located.edge,
				matches = incoming ? Std.string(edge.callee) == identity : Std.string(edge.caller) == identity;
			if (!matches)
				continue;
			var relatedId = incoming ? edge.caller : edge.callee,
				key = Std.string(relatedId),
				relation = grouped.get(key);
			if (relation == null) {
				var item = callHierarchyItem(service, relatedId);
				if (item == null)
					continue;
				grouped.set(key, relation = {item: item, ranges: []});
			}
			relation.ranges.push(edge.span);
		}
		var result = [for (relation in grouped) relation];
		result.sort((left, right) -> Reflect.compare(left.item.identity, right.item.identity));
		for (relation in result)
			relation.ranges.sort((left, right) -> Reflect.compare(left.start, right.start));
		return result;
	}

	public static function typeHierarchyItem(service:LanguageService,
			identity:SemanticSymbolId):Null<TypeHierarchyItem> {
		var resolved = service.compiler.semanticWorkspace.indexedSymbol(identity);
		if (resolved == null)
			return null;
		var kind = switch resolved.symbol.kind {
			case DeclarationKind.Class: "class";
			case DeclarationKind.Interface: "interface";
			default: return null;
		};
		return {
			identity: Std.string(identity),
			name: LanguageService.sourceName(resolved.symbol.name),
			kind: kind,
			detail: resolved.symbol.name,
			path: resolved.state.source.path,
			span: resolved.symbol.declaration,
			revision: resolved.state.revision
		};
	}

	static function hierarchyTypes(service:LanguageService, identity:String, revision:Int, supertypes:Bool,
			?token:CancellationToken):Array<TypeHierarchyItem> {
		var origin = typeHierarchyItem(service, cast identity);
		if (origin == null || origin.revision != revision)
			return [];
		var identities = supertypes ? service.compiler.semanticWorkspace.directTypeSupertypes(cast identity,
			token) : service.compiler.semanticWorkspace.directTypeSubtypes(cast identity, token),
			result:Array<TypeHierarchyItem> = [];
		for (related in identities) {
			var item = typeHierarchyItem(service, related);
			if (item != null)
				result.push(item);
		}
		result.sort((left, right) -> {
			var name = Reflect.compare(left.name, right.name);
			return name == 0 ? Reflect.compare(left.identity, right.identity) : name;
		});
		return result;
	}
}
