/** Prints the build id of the program that runs (tests/integration/test-app-program-identity.sh). */
class IdentityProbe {
	static function main() {
		var identity = std.process.ProgramIdentity.current();
		Sys.println("identity " + (identity == null ? "none" : identity));
	}
}
