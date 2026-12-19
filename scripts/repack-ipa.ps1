param(
    [Parameter(Mandatory=$true)]
    [string]$DylibPath,

    [string]$BaseIpa = "J:\GTA 5 RP\5IVEIND-RP-V1-c46c340-unsigned.ipa",
    [string]$OutputIpa = "J:\GTA 5 RP\ios-custom-launcher\build\CustomGTAV-Launcher-unsigned.ipa",
    [string]$AppName = "GTA V Custom",
    [string]$BundleId = "com.custom.gtav.launcher"
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $DylibPath)) {
    throw "CustomLauncher.dylib not found at: $DylibPath (build it first via GitHub Actions macOS workflow or Xcode)."
}
if (-not (Test-Path $BaseIpa)) {
    throw "Base IPA not found at: $BaseIpa"
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$projectDir = Split-Path -Parent $scriptDir
$workDir = Join-Path $projectDir "build\win_ipa_work"

if (Test-Path $workDir) {
    Remove-Item -Recurse -Force $workDir
}
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

Write-Host "[1/4] Extracting base engine IPA: $BaseIpa"
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::ExtractToDirectory($BaseIpa, $workDir)

$macosTrash = Join-Path $workDir "__MACOSX"
if (Test-Path $macosTrash) {
    Remove-Item -Recurse -Force $macosTrash
}

$appDir = Join-Path $workDir "Payload\GTAV.app"
if (-not (Test-Path $appDir)) {
    throw "Payload\GTAV.app not found in $BaseIpa"
}

Write-Host "[2/4] Copying CustomLauncher.dylib, FiveM NUI bundle, and injecting LC_LOAD_DYLIB into GTA5"
Copy-Item -Force $DylibPath (Join-Path $appDir "Frameworks\CustomLauncher.dylib")
$nuiSrc = Join-Path $projectDir "nui"
$nuiDst = Join-Path $appDir "custom-nui"
if (Test-Path $nuiSrc) {
    if (Test-Path $nuiDst) { Remove-Item -Recurse -Force $nuiDst }
    Copy-Item -Recurse -Force $nuiSrc $nuiDst
}
python (Join-Path $scriptDir "inject_dylib.py") (Join-Path $appDir "GTA5") "@rpath/CustomLauncher.dylib"
if ($LASTEXITCODE -ne 0) {
    throw "inject_dylib.py failed with exit code $LASTEXITCODE"
}

Write-Host "[3/4] Updating Info.plist ($AppName / $BundleId)"
$plistPath = Join-Path $appDir "Info.plist"
python -c @"
import plistlib
p = r'$plistPath'
with open(p, 'rb') as f:
    pl = plistlib.load(f)
pl['CFBundleDisplayName'] = '$AppName'
pl['CFBundleName'] = '$AppName'
pl['CFBundleIdentifier'] = '$BundleId'
pl['UIFileSharingEnabled'] = True
pl['LSSupportsOpeningDocumentsInPlace'] = True
with open(p, 'wb') as f:
    plistlib.dump(pl, f, fmt=plistlib.FMT_BINARY)
print('[plist] Updated Info.plist successfully.')
"@
if ($LASTEXITCODE -ne 0) {
    throw "Info.plist update failed."
}

$sigDir = Join-Path $appDir "_CodeSignature"
if (Test-Path $sigDir) {
    Remove-Item -Recurse -Force $sigDir
}

Write-Host "[4/4] Repacking unsigned IPA -> $OutputIpa"
$outParent = Split-Path -Parent $OutputIpa
New-Item -ItemType Directory -Force -Path $outParent | Out-Null
if (Test-Path $OutputIpa) {
    Remove-Item -Force $OutputIpa
}

python -c @"
import os, zipfile
work = r'$workDir'
out = r'$OutputIpa'
payload = os.path.join(work, 'Payload')
with zipfile.ZipFile(out, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
    for root, dirs, files in os.walk(payload):
        rel_dir = os.path.relpath(root, work).replace('\\', '/') + '/'
        di = zipfile.ZipInfo(rel_dir)
        di.create_system = 3
        di.external_attr = (0o040755 << 16)
        zf.writestr(di, b'')
        for fn in files:
            full = os.path.join(root, fn)
            rel = os.path.relpath(full, work).replace('\\', '/')
            zi = zipfile.ZipInfo(rel)
            zi.create_system = 3  # Unix (required for iOS executable permissions)
            is_exec = (rel == 'Payload/GTAV.app/GTA5') or rel.endswith('.dylib')
            mode = 0o100755 if is_exec else 0o100644
            zi.external_attr = (mode << 16)
            with open(full, 'rb') as fp:
                zf.writestr(zi, fp.read(), compress_type=zipfile.ZIP_DEFLATED)
print(f'[zip] Wrote {out} with Unix dirs + +x permissions on GTA5 and Frameworks/*.dylib')
"@

Write-Host "[DONE] Unsigned IPA ready: $OutputIpa"
