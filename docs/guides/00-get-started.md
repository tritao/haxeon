# Get started

This guide installs everything you need to build Haxeon apps from a release archive: a C and C++ toolchain, CMake, and the
`haxeon` CLI. You do not need a source checkout. Next, [Your first app](01-first-app.md) creates and runs a counter app.

Haxeon is pre-1.0: the language, the CLI and the packages may change between releases.

## Install a C and C++ toolchain and CMake

The app template uses Haxeon's UI package, which includes C and C++ code. Desktop app builds need a C and C++
compiler, CMake 3.24 or later (required by the SDK's desktop runners), and Ninja. Pure Haxe console programs run in
development mode without these tools; ahead-of-time release builds need a native toolchain.

On Debian, Ubuntu and their derivatives, which also installs the development files of GTK, OpenGL and Fontconfig that an
app's window needs:

```sh
sudo apt-get install build-essential cmake ninja-build pkg-config libgtk-3-dev libgl1-mesa-dev libfontconfig1-dev
```

On Fedora and RHEL:

```sh
sudo dnf install gcc gcc-c++ make cmake ninja-build pkgconf-pkg-config gtk3-devel mesa-libGL-devel fontconfig-devel
```

Some older releases (Ubuntu 22.04, for one) ship a CMake older than 3.24: install a newer one from
<https://cmake.org/download/>.

On macOS, the Xcode command line tools and, with [Homebrew](https://brew.sh), CMake and Ninja:

```sh
xcode-select --install
brew install cmake ninja
```

On Windows, Visual Studio's Build Tools with the C++ tools, and CMake:

```powershell
winget install Microsoft.VisualStudio.2022.BuildTools --override "--passive --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"
winget install Kitware.CMake
```

Full Visual Studio with the "Desktop development with C++" workload works too. Haxeon detects it automatically—no
developer prompt required.

## Install Haxeon

Download the release archive for your system from the [releases page](https://github.com/tritao/haxeon/releases):
`haxeon-VERSION-linux-x86_64.tar.gz`, `haxeon-VERSION-linux-arm64.tar.gz`, `haxeon-VERSION-macos-arm64.tar.gz` or
`haxeon-VERSION-windows-x86_64.zip`. An archive holds one directory, which is all of Haxeon: the compiler, the runtime, the standard library and the first-party
packages ([Releases](../reference/RELEASES.md) lists what is in it). Unpack it anywhere and put its `bin` directory on
your `PATH`. On Linux and macOS:

```sh
tar -xzf haxeon-VERSION-linux-x86_64.tar.gz
export PATH="$PWD/haxeon-VERSION-linux-x86_64/bin:$PATH"
```

On macOS, the archives are not signed yet; clear the quarantine attribute before the first run:

```sh
xattr -dr com.apple.quarantine haxeon-VERSION-macos-arm64
```

Add the `export` line, with the full path, to your shell's startup file (`~/.bashrc`, `~/.zshrc`) to keep it. On
Windows, in PowerShell:

```powershell
Expand-Archive haxeon-VERSION-windows-x86_64.zip -DestinationPath .
$env:Path = "$PWD\haxeon-VERSION-windows-x86_64\bin;$env:Path"
```

and add the `bin` directory to your user's `Path` in the system settings to keep it.

The directory can go anywhere, but keep it whole: `bin/haxeon` finds everything else from where it is. Haxeon never
writes into it; what it builds for all your projects goes under `~/.haxeon/cache`.

## Check the installation

```sh
haxeon --version
haxeon doctor
```

`haxeon doctor` checks that the release is complete, then looks for the toolchain the way a build does, with one line
for each part. On Linux, with everything installed, that part of its report reads:

```text
ok: C compiler (cc)
ok: C++ compiler (c++)
ok: CMake 3.28.3
ok: build tool (ninja)
ok: pkg-config
ok: GTK 3 development files (pkg-config gtk+-3.0)
ok: OpenGL development files (pkg-config gl)
ok: Fontconfig development files (pkg-config fontconfig)
```

A `missing:` line names what it did not find, and the end of the report prints the command above that installs it on
your system. [The doctor reference](../reference/cli/project.md#doctor) says what each check looks at.

## Editor and debugging

Install `haxeon-vscode-VERSION.vsix` from the [releases page](https://github.com/tritao/haxeon/releases) for diagnostics,
completion, and integrated debugging:

```sh
code --install-extension haxeon-vscode-VERSION.vsix
```

Open a folder containing `haxeon.toml`, set a breakpoint in a `.hx` file, and press **F5**. The debugger supports x64
Linux, Windows, and Intel macOS; Apple Silicon macOS is not supported yet. See
[Editor, LSP, and debugging](../reference/EDITOR_AND_LSP.md) for attach configurations, permissions, and LSP features.

## Next

[Your first app](01-first-app.md) creates an app, runs it, changes it while it runs, and builds it for shipping.
