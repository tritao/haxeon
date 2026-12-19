package haxeon.platform.system;

import haxeon.platform.NativeKitError;

/** What NativeKit reports about a notification, which the event pump hands to it alone. */
internal enum NotificationSignal {
	Delivered(request:Int64);
	Activated(request:Int64, action:String);
	Dismissed(request:Int64);
	Failed(request:Int64, error:NativeKitError);
}
