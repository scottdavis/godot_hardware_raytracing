param([switch]$DebugBuild)
$ErrorActionPreference = "Stop"
Push-Location $PSScriptRoot
try {
    $profile = if ($DebugBuild) { "debug" } else { "release" }
    if ($DebugBuild) { cargo build --locked } else { cargo build --locked --release }
    if ($LASTEXITCODE -ne 0) { throw "Cargo build failed" }
    $bin = "addons/hardware_raytracing/bin"
    New-Item -ItemType Directory -Force $bin | Out-Null
    Copy-Item "target/$profile/godot_rt.dll" $bin
} finally {
    Pop-Location
}
