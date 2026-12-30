import profiler.DiagnosticsClient;
import runtime.NumberText;
import std.process.Environment;

class HldiAuthMain {
	static function rejected(port:Int, token:Null<String>):Bool {
		try {
			var client = new DiagnosticsClient("127.0.0.1", port, 3.0, token);
			client.close();
			return false;
		} catch (_:Dynamic)
			return true;
	}

	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 2 ? NumberText.parseIntPrefix(args[0]) : null;
		if (port == null)
			throw "Usage: hldi-auth-test.hl PORT TOKEN";
		if (!rejected(port, null))
			throw "missing HLDI token was accepted";
		if (!rejected(port, args[1] + "-wrong"))
			throw "incorrect HLDI token was accepted";
		var client = new DiagnosticsClient("127.0.0.1", port, 3.0, args[1]);
		if (client.hello.capabilities & DiagnosticsClient.CAP_AUTH_REQUIRED == 0)
			throw "endpoint did not advertise required authentication";
		client.status();
		client.close();
		println("PASS: HLDI rejects missing and incorrect credentials");
	}
}
