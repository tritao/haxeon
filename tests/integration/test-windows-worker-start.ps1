# The compiler worker on Windows (tests/tooling/WindowsWorkerStartMain.hx): its start returns while it runs on and leaves the
# CLI's output pipe alone, the worker program for these sources (prebuilt by the native build, or built here) serves, and
# publishing a program waits while another program briefly holds it open.
# The main is built with the self-hosted compiler, as the CLI is, and with the pinned Haxe when the checkout has it, whose
# HashLink build declares the start's natives itself.
#
#   pwsh tests/integration/test-windows-worker-start.ps1
#
# Needs the checkout's native build (the SDK in out/sdk, or $env:HAXEON_SDK).
$ErrorActionPreference = "Stop"

$RepoDir = (Resolve-Path (Join-Path $PSScriptRoot "../..")).Path
$Sdk = if ($env:HAXEON_SDK) { $env:HAXEON_SDK } else { Join-Path $RepoDir "out/sdk" }
$Hl = Join-Path $Sdk "bin/hl.exe"
if (-not (Test-Path $Hl)) { throw "No VM at ${Hl}: build the checkout first" }
$env:PATH = (Join-Path $RepoDir "out") + ";" + (Join-Path $Sdk "bin") + ";" + $env:PATH
$Work = Join-Path ([IO.Path]::GetTempPath()) ("haxeon-worker-start-" + [Guid]::NewGuid().ToString("N"))
$Main = "tests/tooling/WindowsWorkerStartMain.hx"

function Invoke-Checked([string]$What, [string]$Program, [string[]]$Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$What failed with exit $LASTEXITCODE" }
}

$Pushed = $false
try {
    New-Item -ItemType Directory -Path $Work | Out-Null
    Push-Location $RepoDir
    $Pushed = $true

    $Builds = @()
    # The sources the self-hosted compiler reads, as CompilerSources.selfHostedArguments lists them, and this main.
    $Sources = @(foreach ($Root in "src", "stdlib", "lib/portable") {
        Get-ChildItem -Path $Root -Recurse -File -Filter *.hx |
            ForEach-Object { $_.FullName.Substring($RepoDir.Length + 1).Replace("\", "/") }
    }) + $Main
    [Array]::Sort($Sources, [StringComparer]::Ordinal)
    $SourcesFile = Join-Path $Work "sources.txt"
    [IO.File]::WriteAllText($SourcesFile, ($Sources -join "`n") + "`n")
    $SelfHosted = Join-Path $Work "self-hosted.hl"
    Invoke-Checked "The self-hosted build" $Hl @("bootstrap/compiler.hl", "--build-mode=release", "--compat=haxe",
        "--entry=WindowsWorkerStartMain", "--root=src", "--root=stdlib", "--root=stdlib/compat", "--root=lib/portable", "--root=tests/tooling",
        "--sources-file=$SourcesFile", "--output=$SelfHosted")
    $Builds += $SelfHosted
    $Haxe = Join-Path $RepoDir ".tools/haxe/haxe.exe"
    if (Test-Path $Haxe) {
        $Stock = Join-Path $Work "stock.hl"
        Invoke-Checked "The pinned Haxe build" $Haxe @("common.hxml", "-cp", "tests/tooling", "-main", "WindowsWorkerStartMain",
            "-hl", $Stock)
        $Builds += $Stock
    } else {
        Write-Output "SKIP: no pinned Haxe at $Haxe; only the self-hosted build runs"
    }

    $Stamp = Join-Path $Work "stamp.txt"
    Invoke-Checked "The prebuilt worker's stamp" "cmake" @("-DMODE=stamp", "-DCHECKOUT=$RepoDir",
        "-DCOMPILER=$RepoDir/bootstrap/compiler.hl", "-DSTAMP=$Stamp", "-P", "cmake/haxeon-compiler-server.cmake")

    foreach ($Build in $Builds) {
        $Name = [IO.Path]::GetFileNameWithoutExtension($Build)
        $Directory = Join-Path $Work $Name
        New-Item -ItemType Directory -Path $Directory | Out-Null
        Write-Output "== $Name build"
        Invoke-Checked "The worker start ($Name)" $Hl @($Build, "start", $Sdk, $Directory, $Build)
    }
    # One build is enough for the program: both builds run the same CLI code to make it.
    Invoke-Checked "The worker program" $Hl @($SelfHosted, "artifact", $Sdk, (Join-Path $Work "self-hosted"), $Stamp)
    $Publish = Join-Path $Work "publish"
    New-Item -ItemType Directory -Path $Publish | Out-Null
    Invoke-Checked "Publishing a held file" $Hl @($SelfHosted, "publish", $Publish)
    exit 0
} finally {
    if ($Pushed) { Pop-Location }
    if (Test-Path $Work) { Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue }
}
