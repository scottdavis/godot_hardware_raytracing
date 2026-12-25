$ErrorActionPreference = "Stop"
Push-Location $PSScriptRoot
try {
    cargo build --locked
    if ($LASTEXITCODE -ne 0) { throw "Cargo build failed" }
    $bin = "addons/hardware_raytracing/bin"
    New-Item -ItemType Directory -Force $bin | Out-Null
    Copy-Item target/debug/godot_rt.dll $bin
} finally {
    Pop-Location
}
