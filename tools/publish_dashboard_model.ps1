<#
Export the owner's dashboard detector for Pinova (phones + server).

  .\tools\publish_dashboard_model.ps1 C:\path\dashboard_yolo26s.pt [-Note "finetune 2"]

1. ONNX on this laptop (venv %LOCALAPPDATA%\pinova-yolo, created on first run).
2. TFLite in Docker (Ultralytics exports it on Linux only; image built once).
3. Bench both on the real dashboard photos (wrong <= 1 %, right >= 95 %).
4. A folder web\models\dashboard_detector\dist\<version>\ with model.onnx,
   model.tflite, manifest.json: upload it on the web dashboard
   (Mô hình quét đồng hồ), try it, then activate. Phones update by themselves.
#>
param(
    [Parameter(Mandatory = $true)][string]$Pt,
    [string]$Note = ''
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$pt = (Resolve-Path $Pt).Path
$venv = Join-Path $env:LOCALAPPDATA 'pinova-yolo'
$py = Join-Path $venv 'Scripts\python.exe'
if (-not (Test-Path $py)) {
    python -m venv $venv
    & $py -m pip install -q --upgrade pip
    & $py -m pip install -q torch torchvision --index-url https://download.pytorch.org/whl/cpu
    & $py -m pip install -q 'ultralytics==8.4.220' onnx onnxruntime
}
$work = Join-Path $env:TEMP ('pinova-yolo-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $work | Out-Null
Copy-Item $pt (Join-Path $work 'model.pt')

# TFLite in Docker
docker image inspect pinova-yolo-export *> $null
if ($LASTEXITCODE -ne 0) {
    docker build -t pinova-yolo-export (Join-Path $repo 'tools\yolo_export')
    if ($LASTEXITCODE -ne 0) { throw 'docker build failed' }
}
$export = "from ultralytics import YOLO; print(YOLO('model.pt').export(format='litert', imgsz=640, quantize='w8a32'))"
docker run --rm -v "${work}:/work" pinova-yolo-export python -c $export
if ($LASTEXITCODE -ne 0) { throw 'TFLite export failed' }
$tflite = Get-ChildItem -Path $work -Recurse -Filter '*.tflite' | Select-Object -First 1
if (-not $tflite) { throw 'no .tflite produced' }

$stage = Join-Path $work 'out'
$env:PYTHONIOENCODING = 'utf-8'
& $py (Join-Path $repo 'web\scripts\dashboard_model_export.py') (Join-Path $work 'model.pt') $stage --tflite $tflite.FullName --note $Note
$passed = $LASTEXITCODE -eq 0
$manifest = Get-Content (Join-Path $stage 'manifest.json') -Raw | ConvertFrom-Json
$dist = Join-Path $repo ("web\models\dashboard_detector\dist\" + $manifest.version)
New-Item -ItemType Directory -Force $dist | Out-Null
Copy-Item (Join-Path $stage '*') $dist
Remove-Item -Recurse -Force $work
Write-Host ("Folder: {0}" -f $dist)
if (-not $passed) { Write-Warning 'Bench not passed: the server will not activate this version.' }
