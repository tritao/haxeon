import Support.misuses;
import haxeon.platform.BindingError;
import haxeon.platform.BindingErrorKind;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitException;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.PlatformError;
import haxeon.platform.interop.DisposalRegistry;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.test.Expect;

/** A code that is the program's mistake throws a `BindingError`, by any way it is read but an event's. */
@:test function mistakesThrow():Void {
	misuses(InvalidArgument, () -> _ = NativeKitStatus.error(ErrorInvalidArgument, "test", null));
	misuses(Disposed, () -> NativeKitStatus.check(ErrorInvalidHandle, "test", null));
	misuses(InvalidState, () -> _ = NativeKitStatus.result(ErrorWrongThread, "test", null));
	Expect.that(NativeKitStatus.reported(ErrorWrongThread, "why").match(Failed(_, _)));
	// Success is no failure to name.
	misuses(InvalidState, () -> _ = NativeKitStatus.error(NativeResult.Ok, "test", null));
}

/** A code that is the environment's answer is a `NativeKitError`, with NativeKit's explanation. */
@:test function answersAreValues():Void {
	Expect.that(NativeKitStatus.result(NativeResult.Ok, "test", null).isOk());
	Expect.equal(NativeKitStatus.made(NativeResult.Ok, "test", null, () -> 3).unwrap(), 3);
	var made = false;
	Expect.that(NativeKitStatus.made(ErrorNotFound, "test", null, () -> made = true).match(Err(NotFound)));
	Expect.that(!made, "a failed call has no value to make");
	Expect.that(NativeKitStatus.error(ErrorQueueFull, "test", null).match(Busy));
	Expect.that(NativeKitStatus.error(IoAddressInUse, "test", null).match(Network(AddressInUse)));
	Expect.equal(NativeKitStatus.error(HttpTls, "test", "expired").describe(), "TLS failed: expired");
	Expect.equal(NativeKitStatus.error(ErrorUnsupported, "test", null).describe(), "not supported");
}

/** An answer thrown where there is no `Result` keeps what it was, and is caught with the mistakes as a `PlatformError`. */
@:test function thrownAnswers():Void {
	switch Expect.throws(() -> NativeKitStatus.check(ErrorSurfaceLost, "surface.present", "gone")) {
		case error is NativeKitException:
			Expect.that(error.error.match(SurfaceLost));
			Expect.equal(error.code, NativeResult.ErrorSurfaceLost.rawValue);
			Expect.equal('${error.domain} ${error.operation}', "nativekit surface.present");
		case error:
			Expect.that(false, 'expected a NativeKitException, got $error');
	}
	final mistake:PlatformError = BindingError.invalidData("Decoder.read", "short");
	Expect.equal(mistake.message, "Decoder.read failed (4) [haxeon-bindings]: short");
	Expect.equal(PlatformError("lib", 9, "call", null).message, "call failed (9) [lib]");
}

/** An owner's cleanups run latest first; one that throws stays registered, and does not keep the others from running. */
@:test function cleanupsRunLatestFirst():Void {
	final registry = DisposalRegistry(), log:Array<String> = [];
	var broken = true;
	_ = registry.register(() -> log.push("a"));
	_ = registry.register(() -> {
		if (broken)
			throw Exception("b");
		log.push("b");
	});
	final detached = registry.register(() -> log.push("c"));
	_ = registry.register(() -> log.push("d"));
	detached.detach();
	Expect.equal(registry.count(), 3);
	Expect.equal(Expect.throws(registry.releaseAll)?.message ?? "", "b");
	Expect.equal(log.join(" "), "d a");
	Expect.equal(registry.count(), 1);
	broken = false;
	registry.releaseAll();
	Expect.equal(log.join(" "), "d a b");
	Expect.equal(registry.count(), 0);
}
