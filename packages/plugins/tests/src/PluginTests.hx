import haxeon.plugins.PluginBridge;
import haxeon.plugins.SourcePlugin;
import std.test.Expect;
import sys.FileSystem;
import sys.io.File;

@:test function bridgeRoundTripWithUnicode():Void {
	PluginBridge.install((op, token, a, b, c) -> 'op=$op:$token:$a:$b:$c');
	defer PluginBridge.close();
	var out = PluginBridge.call(7, "tok", "é😀", "b", "c");
	Expect.equal(out, "op=7:tok:é😀:b:c");
}

@:test function sourcePluginCompileHotPatchAndStatefulReload():Void {
	var dir = haxe.io.Path.join([Sys.getCwd(), "packages/plugins/tests/build/tmp-plugin"]);
	if (!FileSystem.exists(dir))
		FileSystem.createDirectory(dir);
	var sourcePath = haxe.io.Path.join([dir, "SamplePlugin.hx"]);
	var v1 = [
		'import HaxeonPluginHost;',
		'class State {',
		'  public static var count:Int = 0;',
		'}',
		'function stateVersion():Int return 1;',
		'function saveState():String return "" + State.count;',
		'function restoreState(s:String):Void { var parsed = Int.parse(s); State.count = switch parsed { case Ok(v): v; case Err(_): 0; }; }',
		'function bump():Int { State.count += 1; return State.count; }',
		'function hostEcho():Int { return HaxeonPluginHost.hostCall(1, "t", "hi-é😀", "", "") == "echo:hi-é😀" ? 1 : 0; }',
		'function main():Void {}',
	].join("\n");
	File.saveContent(sourcePath, v1);

	PluginBridge.install((op, _, a, _, _) -> op == 1 ? 'echo:$a' : "");
	defer PluginBridge.close();
	var plugin = SourcePlugin({
		entry: "SamplePlugin",
		sources: [sourcePath],
		ffiInterfaces: [{name: "HaxeonPluginHost.hxi", content: PluginBridge.NATIVE_INTERFACE}]
	});
	defer plugin.dispose();
	Expect.equal(plugin.callInt("hostEcho"), 1);
	Expect.equal(plugin.callInt("bump"), 1);
	Expect.equal(plugin.callInt("bump"), 2);

	// Compatible function-body edit -> live patch preserves in-memory State.count (2 -> 12).
	var v2 = StringTools.replace(v1, "State.count += 1", "State.count += 10");
	File.saveContent(sourcePath, v2);
	switch plugin.refresh() {
		case Ok(Patched(_)):
		case Ok(other): Expect.fail('expected Patched, got $other');
		case Err(err): Expect.fail('patch failed: $err');
	}
	Expect.equal(plugin.callInt("bump"), 12);

	// Structural edit (new static field) -> full reload restores State.count (12 -> 22).
	var v3 = StringTools.replace(v2, "public static var count:Int = 0;",
		"public static var count:Int = 0;\n  public static var extra:Int = 99;");
	File.saveContent(sourcePath, v3);
	switch plugin.refresh() {
		case Ok(Reloaded(_, restored)):
			Expect.equal(restored, true);
		case Ok(other): Expect.fail('expected Reloaded, got $other');
		case Err(err): Expect.fail('reload failed: $err');
	}
	Expect.equal(plugin.callInt("bump"), 22);
}
