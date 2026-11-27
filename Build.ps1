$ErrorActionPreference = 'Stop'
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$install = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $install) { throw 'MSVC x64 C++ tools from Visual Studio 2022 are required.' }
$compiler = Get-ChildItem (Join-Path $install 'VC\Tools\MSVC') -Directory |
    Sort-Object { [version]$_.Name } -Descending |
    ForEach-Object { Join-Path $_.FullName 'bin\Hostx64\x64' } |
    Where-Object { Test-Path (Join-Path $_ 'cl.exe') } |
    Select-Object -First 1
if (-not $compiler) { throw 'Could not find cl.exe.' }
$buildDir = Join-Path $PSScriptRoot '.build'
$outputDir = Join-Path $PSScriptRoot 'driver\bin\win64'
New-Item -ItemType Directory -Force $buildDir, $outputDir | Out-Null
Push-Location $buildDir
try {
    & (Join-Path $compiler 'lib.exe') /nologo /machine:x64 '/def:..\src\kernel32.def' /out:kernel32.lib
    if ($LASTEXITCODE) { throw "Kernel32 import library failed ($LASTEXITCODE)." }
    & (Join-Path $compiler 'lib.exe') /nologo /machine:x64 '/def:..\src\ucrtbase.def' /out:ucrtbase.lib
    if ($LASTEXITCODE) { throw "UCRT import library failed ($LASTEXITCODE)." }
    & (Join-Path $compiler 'cl.exe') /nologo /c /std:c++17 /O2 /GL- /GS- /GR- /Zl /W4 '/Fo:driver.obj' '..\src\driver.cpp'
    if ($LASTEXITCODE) { throw "Compiler failed ($LASTEXITCODE)." }
    & (Join-Path $compiler 'link.exe') /nologo /dll /noentry /nodefaultlib /machine:x64 /dynamicbase /nxcompat /implib:driver_QuestStickFilter.lib '/out:..\driver\bin\win64\driver_QuestStickFilter.dll' driver.obj kernel32.lib ucrtbase.lib
    if ($LASTEXITCODE) { throw "Linker failed ($LASTEXITCODE)." }
} finally {
    Pop-Location
}
