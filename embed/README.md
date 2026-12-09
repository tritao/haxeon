# Embedded compiler and runtime

Depend on the `haxeon-compiler` package at this directory to compile and run
Haxeon source inside a host application:

```json
"dependencies": {
  "haxeon-compiler": { "path": "../haxeon/embed" }
}
```

The package exposes the `compiler` API from `src`; loading and running what it
builds is the standard library's `std.code`. It has no entry point and leaves
the package names unchanged. Its explicit source manifest seeds the compiler
API; its remaining modules resolve on demand from the source root. Compiler command-line entry modules
are excluded, so the package does not replace a host application's `Main`.
The host CLI supplies the matching standard library and native runtime; this is currently a
HashLink host package.

Create a compiler with `new Compiler()`.
Register any host interfaces with `addFfiInterface` before the first compile,
then update source modules and compile an entry module. Add source roots for
libraries used by generated programs; the compiler does not automatically
inherit the host application's sources.

Load the build's module sections (`BackendArtifacts.hashLinkBytes`) with its
`runtimeIdentity` through `std.code.LoadedModule.load`, find each function's id by
name (`requireFunctionId`) and call it, and dispose the loaded module when
finished. Module-level functions use unqualified export
names; class methods use their qualified names. Live updates require publication
tracking and acknowledgement/rejection of the compiler's proposed revisions.

`tests/integration/test-compiler-embedding.sh` builds a package consumer that
compiles a guest program and executes its exported function. It also accepts
`--self-hosted` to check the refreshed bootstrap compiler.
