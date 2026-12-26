import compiler.Compiler;
import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.semantic.SemanticSignature;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.typing.MissingMember;

/**
 * Formatting a type for a missing-member diagnostic (`MissingMember.haxeType`) or general display
 * (`SemanticSignature.display`) must terminate on recursive anonymous structures, both when a static
 * extension subsequently resolves the call and when the missing-field error stands.
 */
class MissingMemberRecursiveTypeMain {
	static function main():Void {
		staticExtensionOnRecursiveTypedef();
		missingFieldDiagnosticsOnRecursiveTypedefs();
		sharedNonCyclicStructureExpandsBothUses();
		unnamedCyclicStructureTerminates();
		Sys.println("PASS: missing member formatting on recursive types");
	}

	/**
	 * A static extension call on a recursive typedef first constructs a `MissingMember` error before
	 * `CallResolver` falls back to `using` extensions. That must not recurse infinitely.
	 */
	static function staticExtensionOnRecursiveTypedef():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("App.hx",
			'
using App.Extensions;

typedef Node = {
	var left:Null<Node>;
	var right:Null<Node>;
}

class Extensions {
	public static function check(node:Node):Int {
		var sum = 1;
		if (node.left != null && node.right != null) {
			sum += node.left.check() + node.right.check();
		}
		return sum;
	}
}

class App {
	public static function main():Int {
		var leaf:Node = {left: null, right: null};
		var root:Node = {left: leaf, right: leaf};
		return root.check();
	}
}
');
		compiler.compile("App");
	}

	static function missingFieldDiagnosticsOnRecursiveTypedefs():Void {
		for (entry in [
			{
				source: 'typedef Node = { left:Null<Node>, right:Null<Node> };
function main():Int { var n:Node = {left: null, right: null}; n.nope(); return 0; }',
				message: 'Node has no field nope'
			},
			{
				source: 'typedef Left = { right:Null<Right> };
typedef Right = { left:Null<Left> };
function main():Int { var l:Left = {right: null}; l.nope(); return 0; }',
				message: 'Left has no field nope'
			},
			{
				source: 'typedef Node = { left:Null<Node> };
typedef Wrapper = { node:Node };
function main():Int { var w:Wrapper = {node: {left: null}}; w.nope(); return 0; }',
				message: '{ node : Node } has no field nope'
			},
			{
				source: 'typedef Node = { left:Null<Node> };
function main():Int { var nodes:Array<Node> = []; nodes.nope(); return 0; }',
				message: 'Array<Node> has no field nope'
			},
			{
				source: 'typedef Wrap<T> = { item:T, more:Array<Wrap<T>> };
function main():Int { var w:Wrap<Int> = {item: 1, more: []}; w.nope(); return 0; }',
				message: 'Wrap<Int> has no field nope'
			}
		])
			expectCompileError(entry.source, entry.message);
	}

	/** A non-recursive structure reused across sibling fields is a DAG, not a cycle: both fields expand in full. */
	static function sharedNonCyclicStructureExpandsBothUses():Void {
		var pointFields:Array<AnonymousField> = [
			{name: "x", type: CompilerType.TInt, optional: false, isFinal: false},
			{name: "y", type: CompilerType.TInt, optional: false, isFinal: false}
		];
		var point = CompilerType.TAnonymous(SemanticSignature.anonymousTypeName(pointFields), pointFields);
		var segmentFields:Array<AnonymousField> = [
			{name: "a", type: point, optional: false, isFinal: false},
			{name: "b", type: point, optional: false, isFinal: false}
		];
		var segment = CompilerType.TAnonymous(SemanticSignature.anonymousTypeName(segmentFields), segmentFields);
		expectEqual(MissingMember.haxeType(segment), "{ a : { x : Int, y : Int }, b : { x : Int, y : Int } }",
			"shared non-cyclic structure in haxeType");
		expectEqual(SemanticSignature.display(segment), "{a:{x:Int,y:Int},b:{x:Int,y:Int}}",
			"shared non-cyclic structure in display");
	}

	/** Even a cyclic `TAnonymous` without a recursive typedef name must terminate locally instead of overflowing. */
	static function unnamedCyclicStructureTerminates():Void {
		var fields:Array<AnonymousField> = [];
		var cyclic = CompilerType.TAnonymous("$anon:open:0", fields);
		fields.push({name: "self", type: cyclic, optional: false, isFinal: false});
		expectEqual(MissingMember.haxeType(cyclic), "{ self : { ... } }", "unnamed cycle in haxeType");
		expectEqual(SemanticSignature.display(cyclic), "{self:{...}}", "unnamed cycle in display");
	}

	static function expectCompileError(source:String, expectedMessage:String):Void {
		try {
			Frontend.compile(source);
		} catch (error:CompileError) {
			if (error.diagnostic.message != expectedMessage)
				throw 'expected "$expectedMessage", got "${error.diagnostic.message}"';
			return;
		}
		throw 'expected compile error "$expectedMessage"';
	}

	static function expectEqual(actual:String, expected:String, context:String):Void {
		if (actual != expected)
			throw '$context: expected "$expected", got "$actual"';
	}
}
