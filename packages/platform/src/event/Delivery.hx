package haxeon.platform.event;

import haxeon.platform.async.Completion;
import haxeon.platform.system.NotificationSignal;

/**
 * What one polled native event is: nothing, something that happened, which listeners see, a request's answer, a
 * notification signal, or an extension-decoded delivery whose callback runs after the native event is released.
 */
internal enum Delivery {
	Nothing;
	Happened(event:PlatformEvent);
	Answered(completion:Completion);
	Notified(signal:NotificationSignal);
	Handled(deliver:Void->Void);
}
