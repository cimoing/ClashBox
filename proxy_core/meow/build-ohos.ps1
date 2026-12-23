#Requires -Version 5.1
<#
.SYNOPSIS
    Cross-compile libmeow.so for HarmonyOS (OpenHarmony) on Windows.

.DESCRIPTION
    Windows counterpart of build-ohos.sh. The SDK's aarch64-unknown-linux-ohos-clang
    wrapper is a POSIX shell script and cannot be spawned by cargo on Windows, so this
    script drives clang.exe directly. When the native SDK lives in a path that contains
    whitespace (e.g. "DevEco Studio"), a directory junction without whitespace is created
    under ohos-sdk\ so that the sysroot can be passed through CFLAGS and CMake.

.PARAMETER OhosNativeHome
    Path to <sdk>/native. Defaults to $env:OHOS_NATIVE_HOME, then searches the standalone
    OpenHarmony SDK (D:\AppData\Local\OpenHarmony\Sdk, %LOCALAPPDATA%\OpenHarmony\Sdk,
    $env:DEVECO_SDK_HOME; both <root>\native and <root>\<version>\native) and finally the
    native SDK bundled with the DevEco Studio found on PATH.

.PARAMETER Target
    Rust target triple. aarch64-unknown-linux-ohos (default) maps to ABI arm64-v8a,
    x86_64-unknown-linux-ohos maps to ABI x86_64.

.PARAMETER OutDir
    Directory that receives libmeow.so. Defaults to proxy_core\libs\<ABI>.

.PARAMETER CargoHome
    Optional CARGO_HOME for this build. Use it when the default cargo home sits in a
    path that the native toolchain cannot handle.

.PARAMETER NoSubmodule
    Do not initialise the meow-rs git submodule.

.PARAMETER Offline
    Pass --offline to cargo and skip rustup target add when the target is missing.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File proxy_core\meow\build-ohos.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File proxy_core\meow\build-ohos.ps1 -OhosNativeHome "D:\App\DevEco Studio\sdk\default\openharmony\native"
#>
[CmdletBinding()]
param(
    [string]$OhosNativeHome = '',
    [ValidateSet('aarch64-unknown-linux-ohos', 'x86_64-unknown-linux-ohos')]
    [string]$Target = 'aarch64-unknown-linux-ohos',
    [string]$OutDir = '',
    [string]$CargoHome = '',
    [switch]$NoSubmodule,
    [switch]$Offline
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$MeowDir = $PSScriptRoot
$ProxyCoreDir = Split-Path -Parent $MeowDir
$RepoRoot = Split-Path -Parent $ProxyCoreDir
$SubmodulePath = 'proxy_core/meow/meow-rs'

if ($Target -eq 'x86_64-unknown-linux-ohos') {
    $ClangArch = 'x86_64-linux-ohos'
    $Abi = 'x86_64'
} else {
    $ClangArch = 'aarch64-linux-ohos'
    $Abi = 'arm64-v8a'
}
$EnvKey = $Target.Replace('-', '_')
# Cargo only honours CARGO_TARGET_<TRIPLE>_LINKER when the triple is upper-case.
$EnvKeyUpper = $EnvKey.ToUpper()

function Get-EnvVar([string]$Name) {
    return [Environment]::GetEnvironmentVariable($Name, 'Process')
}

$SavedEnv = @{}
function Set-EnvVar([string]$Name, [string]$Value) {
    if (-not $SavedEnv.ContainsKey($Name)) {
        $SavedEnv[$Name] = [Environment]::GetEnvironmentVariable($Name, 'Process')
    }
    [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
}

function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    # Compiler warnings arrive on stderr. Under `2>&1` Windows PowerShell 5.1
    # wraps them as error records, which would abort the script with Stop, so
    # only the exit code decides success.
    $ErrorActionPreference = 'Continue'
    & $Exe @Arguments
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($code -ne 0) {
        throw "$Exe failed with exit code $code"
    }
}

function Find-NativeHome([string[]]$Roots) {
    # Each root is an SDK root: <root>\native, or a versioned layout <root>\<version>\native (highest wins).
    foreach ($root in $Roots) {
        if (-not (Test-Path $root)) { continue }
        $candidates = @((Join-Path $root 'native'))
        $versions = Get-ChildItem $root -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d+(\.\d+)*$' } |
            Sort-Object -Property { [version]$_.Name } -Descending
        foreach ($version in $versions) { $candidates += (Join-Path $version.FullName 'native') }
        foreach ($candidate in $candidates) {
            if (Test-Path (Join-Path $candidate 'llvm\bin\clang.exe')) { return $candidate }
        }
    }
    return ''
}

function Resolve-NativeHome {
    if ($OhosNativeHome) { return $OhosNativeHome }
    $fromEnv = Get-EnvVar 'OHOS_NATIVE_HOME'
    if ($fromEnv) { return $fromEnv }

    $roots = @()
    # Standalone OpenHarmony SDK (the location used on this machine), then the conventional
    # per-user location, then DEVECO_SDK_HOME.
    foreach ($root in @('D:\AppData\Local\OpenHarmony\Sdk', (Join-Path $env:LOCALAPPDATA 'OpenHarmony\Sdk'), (Get-EnvVar 'DEVECO_SDK_HOME'))) {
        if ($root) { $roots += $root }
    }
    # DevEco Studio on PATH: <DevEco Studio>\bin\devecostudio64.exe -> <DevEco Studio>\sdk\default\openharmony
    $deveco = Get-Command 'devecostudio64.exe' -ErrorAction SilentlyContinue
    if ($deveco) {
        $roots += Join-Path (Split-Path -Parent (Split-Path -Parent $deveco.Source)) 'sdk\default\openharmony'
    }

    $found = Find-NativeHome $roots
    if ($found) { return $found }
    throw 'OHOS native SDK not found. Pass -OhosNativeHome or set OHOS_NATIVE_HOME.'
}

function Ensure-Junction([string]$Link, [string]$TargetPath) {
    if (Test-Path $Link) {
        $item = Get-Item $Link -Force
        if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "$Link exists and is not a directory junction; remove it manually."
        }
        # Delete the junction only; RemoveDirectory never descends into the target.
        [IO.Directory]::Delete($Link, $false)
    }
    New-Item -ItemType Directory -Path (Split-Path -Parent $Link) -Force | Out-Null
    New-Item -ItemType Junction -Path $Link -Target $TargetPath | Out-Null
}

try {
    $NativeHome = (Resolve-Path (Resolve-NativeHome)).ProviderPath
    foreach ($relative in @('llvm\bin\clang.exe', 'llvm\bin\clang++.exe', 'llvm\bin\llvm-ar.exe', 'llvm\bin\llvm-readelf.exe', 'sysroot\usr\include\napi\native_api.h')) {
        if (-not (Test-Path (Join-Path $NativeHome $relative))) {
            throw "OHOS native SDK is incomplete: $NativeHome is missing $relative"
        }
    }

    # The sysroot travels inside CFLAGS / CMAKE_*_FLAGS, where whitespace would split the
    # path. Reach the SDK through a whitespace-free junction when its real path has spaces.
    if ($NativeHome -match '\s') {
        $Sdk = Join-Path $MeowDir 'ohos-sdk\native'
        Ensure-Junction $Sdk $NativeHome
        Write-Host "using junction $Sdk -> $NativeHome"
    } else {
        $Sdk = $NativeHome
    }
    $Sdk = $Sdk.Replace('\', '/')
    $ClangDir = "$Sdk/llvm/bin"
    $Sysroot = "$Sdk/sysroot"

    if (-not $NoSubmodule -and -not (Test-Path (Join-Path $MeowDir 'meow-rs\Cargo.toml'))) {
        Write-Host "initialising submodule $SubmodulePath"
        Invoke-Native 'git' @('-C', $RepoRoot, 'submodule', 'update', '--init', $SubmodulePath)
    }
    if (-not (Test-Path (Join-Path $MeowDir 'meow-rs\Cargo.toml'))) {
        throw "meow-rs submodule is missing at $MeowDir\meow-rs"
    }

    $installed = & rustup target list --installed
    if ($LASTEXITCODE -ne 0) { throw "rustup failed with exit code $LASTEXITCODE" }
    if ($installed -contains $Target) {
        Write-Host "rust target $Target is installed"
    } elseif ($Offline) {
        throw "rust target $Target is not installed; rerun without -Offline to add it"
    } else {
        Invoke-Native 'rustup' @('target', 'add', $Target)
    }

    if ($CargoHome) { Set-EnvVar 'CARGO_HOME' $CargoHome }

    # Same contract as build-ohos.sh, but clang.exe is given the wrapper's flags explicitly.
    # (The cc crate adds --target=<triple> on its own, so the sysroot and the musl define are enough here.)
    $CommonFlags = "--sysroot=$Sysroot -D__MUSL__"
    Set-EnvVar "CC_$EnvKey" "$ClangDir/clang.exe"
    Set-EnvVar "CXX_$EnvKey" "$ClangDir/clang++.exe"
    Set-EnvVar "AR_$EnvKey" "$ClangDir/llvm-ar.exe"
    Set-EnvVar "CFLAGS_$EnvKey" $CommonFlags
    Set-EnvVar "CXXFLAGS_$EnvKey" $CommonFlags
    # Dependencies such as meow-lwip are also built as cdylib, so cargo does link for the target.
    Set-EnvVar "CARGO_TARGET_${EnvKeyUpper}_LINKER" "$ClangDir/clang.exe"
    # The cmake crate (quiche, aws-lc-sys, boring-sys) passes no -DCMAKE_C_COMPILER for non-MSVC
    # targets; CMake then falls back to the plain CC / CXX variables and the flags above.
    Set-EnvVar 'CC' "$ClangDir/clang.exe"
    Set-EnvVar 'CXX' "$ClangDir/clang++.exe"

    # quiche's build script links -lstdc++, while the OHOS toolchain ships libc++.
    $LinkDir = Join-Path $MeowDir 'ohos-link'
    New-Item -ItemType Directory -Path $LinkDir -Force | Out-Null
    Copy-Item (Join-Path $NativeHome "llvm\lib\$ClangArch\c++\libc++_shared.so") (Join-Path $LinkDir 'libstdc++.so') -Force

    $RustFlags = @((Get-EnvVar 'RUSTFLAGS'), "-C link-arg=--target=$ClangArch", "-C link-arg=--sysroot=$Sysroot", "-L $Sdk/llvm/lib/$ClangArch", "-L $($LinkDir.Replace('\', '/'))") -ne '' -join ' '
    Set-EnvVar 'RUSTFLAGS' $RustFlags.Trim()

    # Crates that build C code through the cmake crate (quiche, aws-lc-sys, ...) and bindgen.
    $CmakeBin = "$Sdk/build-tools/cmake/bin"
    if (Test-Path "$CmakeBin/cmake.exe") {
        Set-EnvVar 'CMAKE' "$CmakeBin/cmake.exe"
    }
    # cmake / ninja / llvm-ar / ld.lld are looked up on PATH, so put the SDK tools first.
    Set-EnvVar 'PATH' "$CmakeBin;$ClangDir;$(Get-EnvVar 'PATH')"
    Set-EnvVar 'CMAKE_GENERATOR' 'Ninja'
    Set-EnvVar 'LIBCLANG_PATH' $ClangDir
    Set-EnvVar "BINDGEN_EXTRA_CLANG_ARGS_$EnvKey" "--target=$ClangArch --sysroot=$Sysroot"

    $CargoArgs = @('build', '--release', '--target', $Target)
    if ($Offline) { $CargoArgs += '--offline' }
    Push-Location $MeowDir
    try {
        Invoke-Native 'cargo' $CargoArgs
    } finally {
        Pop-Location
    }

    $EngineLib = Join-Path $MeowDir "target\$Target\release\libmeow_engine.a"
    if (-not (Test-Path $EngineLib)) { throw "cargo did not produce $EngineLib" }
    if (-not $OutDir) { $OutDir = Join-Path $ProxyCoreDir "libs\$Abi" }
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $Output = Join-Path (Resolve-Path $OutDir).ProviderPath 'libmeow.so'

    $LinkArgs = @(
        '-shared', '-fPIC', '-std=c++17',
        "--target=$ClangArch", "--sysroot=$Sysroot", "-I$Sysroot/usr/include",
        (Join-Path $ProxyCoreDir 'src\main\cpp\meow_napi.cpp'),
        "-L$(Join-Path $MeowDir "target\$Target\release")", '-lmeow_engine',
        '-lace_napi.z', '-lhilog_ndk.z', '-lc++', '-ldl', '-lm', '-lpthread',
        '-Wl,-soname,libmeow.so', '-o', $Output
    )
    Invoke-Native "$ClangDir/clang++.exe" $LinkArgs

    # Self-check: the artifact must be an ELF for the requested architecture and export the NAPI entry points.
    $Header = & "$ClangDir/llvm-readelf.exe" -h $Output
    if ($LASTEXITCODE -ne 0) { throw "llvm-readelf failed with exit code $LASTEXITCODE" }
    $ExpectedMachine = if ($Abi -eq 'arm64-v8a') { 'AArch64' } else { 'Advanced Micro Devices X86-64' }
    if (-not ($Header -match "Machine:\s+$ExpectedMachine")) {
        throw "unexpected machine in $Output; expected $ExpectedMachine"
    }
    $Symbols = & "$ClangDir/llvm-nm.exe" -D --defined-only $Output
    if ($LASTEXITCODE -ne 0) { throw "llvm-nm failed with exit code $LASTEXITCODE" }
    foreach ($Symbol in @('RegisterMeowModule', 'meow_init', 'meow_start_tun')) {
        if (-not ($Symbols -match "\s$Symbol$")) { throw "$Output does not export $Symbol" }
    }

    $Size = [Math]::Round((Get-Item $Output).Length / 1MB, 1)
    Write-Host "wrote $Output ($Size MB)"
} finally {
    foreach ($Name in $SavedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($Name, $SavedEnv[$Name], 'Process')
    }
}
