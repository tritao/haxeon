package haxeon.platform.http;

import haxeon.platform.NativeKitError;

/** What NativeKit reports about an HTTP request, which the event pump hands to its exchange alone. */
internal enum HttpSignal {
	Headers(request:Int64, response:Result<HttpResponse, NativeKitError>);
	DataAvailable(request:Int64);
	Progress(request:Int64, progress:HttpProgress);
	Complete(request:Int64, response:Result<HttpResponse, NativeKitError>);
}
