import haxeon.http.HttpServer;
import haxeon.http.HttpServerOptions;
import haxeon.http.HttpServerRequest;
import haxeon.platform.core.Runtime;
import std.io.Stdio;
import std.json.Json;
import std.process.Environment;

/** The benchmark's server over `haxeon-http`, written as an application would write it. */
function main():Void {
	final arguments = Environment.arguments();
	final file = arguments[0];
	scoped var runtime = Runtime.startHeadless();
	final options = new HttpServerOptions();
	options.maxBodyBytes = 1073741824;
	// One of several processes on a port, which the first was given 0 for.
	if (arguments.length > 1) {
		options.reusePort = true;
		options.port = Int.parse(arguments[1]).unwrapOr(0);
	}
	final server = switch HttpServer.start(runtime.events, options) {
		case Ok(started): started;
		case Err(error): throw new Exception(error.describe());
	}
	// The target `haxeon-aot-async` asks for the handler that may `await`, and here has nothing to wait for.
	if (Environment.variable("HTTP_BENCH_ASYNC") == "1")
		server.onRequestAsync(async request -> handle(request, file));
	else
		server.onRequest(request -> handle(request, file));
	println('PORT ${server.port}');
	_ = Stdio.stdout().flush();
	while (true) {
		runtime.events.wait(Math.POSITIVE_INFINITY);
		while (runtime.events.poll()) {}
	}
}

function handle(request:HttpServerRequest, file:String):Void {
	switch request.path {
		case "/plaintext":
			_ = request.respondText(200, "Hello, World!");
		case "/json":
			final greeting = new Greeting("Hello, World!", request.queryValue("name") ?? "",
				request.headerValue("X-Request-Id") ?? "");
			_ = request.respondText(200, Json.encode(greeting), "application/json");
		case "/upload":
			sumUpload(request);
		case "/file":
			_ = request.respondFile(file);
		case "/events":
			_ = request.beginStream(200, true);
			_ = request.sendSse("ready");
		case _:
			_ = request.respondText(404, "not found");
	}
}

struct Greeting {
	public final message:String;
	public final name:String;
	public final id:String;
}

function sumUpload(request:HttpServerRequest):Void {
	var size = 0, sum = 0;
	request.onBodyData((chunk, eof) -> {
		size += chunk.length;
		for (index in 0...chunk.length)
			sum = (sum + chunk.get(index)) & 0x7fffffff;
		if (eof) _ = request.respondText(200, '$size:$sum');
	});
}
