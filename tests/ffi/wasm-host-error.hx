import HostErrorProbe;
import runtime.wasm.HostError;

// A call the host cannot provide throws runtime.wasm.HostError into the guest, which a typed catch handles.
function main():Int {
	try {
		HostErrorProbe.missingCall(1);
		return 1;
	} catch (error:HostError) {
		return error.message.contains("missing_lib.missing_call") ? 42 : 2;
	}
}
