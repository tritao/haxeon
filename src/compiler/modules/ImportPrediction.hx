package compiler.modules;

import compiler.core.ByteText;
import compiler.core.QualifiedName;

/**
 * The modules an unparsed module's text names, so the graph walk's parses can be made together (`ModuleAnalyzer.prefetchParses`).
 *
 * The walk finds a module's dependencies by parsing it, so a chain of modules, each naming the next, parses one at a time. A
 * textual guess runs ahead of it: it only fills the parse cache, so a module guessed wrongly costs a parse and one missed is
 * parsed by the walk as before. Comments and strings count, `pack.*` imports do not.
 */
class ImportPrediction {
	/** Below this many predicted parses the walk makes them as fast one by one. */
	public static inline final MIN_PARSES = 24;

	/** The unparsed modules reached from `roots` by what their texts name, scanned on `threads` threads. */
	public static function unparsed(modules:Map<String, ModuleState>, roots:Array<String>,
			threads:Int):Array<ModuleState> {
		var candidates = [
			for (state in modules)
				if (state.ast == null && state.outline == null && !ModuleReachability.isPlaceholder(state))
				state
		];
		if (candidates.length < MIN_PARSES)
			return [];
		var named:Array<Array<String>> = [for (_ in 0...candidates.length) []];
		compiler.core.Parallel.forEachWith(candidates.length, threads, () -> 0, (index, _) -> {
			named[index] = names(modules, candidates[index]);
		});
		var references:Map<String, Array<String>> =
			[for (index in 0...candidates.length) candidates[index].name => named[index]];
		var pending = roots.copy(),
			seen:Map<String, Bool> = [],
			result:Array<ModuleState> = [],
			cursor = 0;
		while (cursor < pending.length) {
			var name = pending[cursor++];
			if (seen.exists(name))
				continue;
			seen.set(name, true);
			var state = modules.get(name);
			if (state == null)
				continue;
			var found = references.get(name);
			if (found != null)
				result.push(state);
			// A module already parsed has its dependencies.
			for (dependency in found ?? state.dependencies)
				pending.push(dependency);
		}
		return result;
	}

	/** The modules of `modules` that `state`'s text names, qualified or in its own package. Reads only, so safe in parallel. */
	static function names(modules:Map<String, ModuleState>, state:ModuleState):Array<String> {
		var text = state.source.text,
			length = text.byteLength(),
			owner = QualifiedName.parent(state.name),
			prefix = owner == null ? "" : owner + ".",
			found:Array<String> = [],
			seen:Map<String, Bool> = [],
			index = 0;
		function add(name:String):Void
			if (!seen.exists(name)) {
				seen.set(name, true);
				if (modules.exists(name))
					found.push(name);
			}
		while (index < length) {
			if (!isStart(ByteText.at(text, index))) {
				index++;
				continue;
			}
			var start = index, segment = index;
			while (true) {
				index++;
				while (index < length && isPart(ByteText.at(text, index)))
					index++;
				// A module is named as a type is, so only a capitalized segment ends one.
				if (isUpper(ByteText.at(text, segment))) {
					add(ByteText.slice(text, start, index));
					if (segment == start && prefix != "")
						add(prefix + ByteText.slice(text, start, index));
				}
				if (index + 1 >= length || ByteText.at(text, index) != ".".code
					|| !isStart(ByteText.at(text, index + 1)))
					break;
				segment = ++index;
			}
		}
		return found;
	}

	static inline function isUpper(code:Int):Bool
		return code >= "A".code && code <= "Z".code;

	static inline function isStart(code:Int):Bool
		return isUpper(code) || (code >= "a".code && code <= "z".code) || code == "_".code;

	static inline function isPart(code:Int):Bool
		return isStart(code) || (code >= "0".code && code <= "9".code);
}
