<#
Export the owner's dashboard detector for Pinova (phones + server).

  .\tools\publish_dashboard_model.ps1 C:\path\dashboard_yolo26s.pt [-Note "finetune 2"]

1. ONNX (server) and TFLite fp16 (phones, onnx2tf) on this laptop, in the
   venv %LOCALAPPDATA%\pinova-yolo (created on first run, about 2 GB).
2. Bench both on the real dashboard photos (wrong <= 1 %, right >= 95 %).
3. A folder web\models\dashboard_detector\dist\<version>\ with model.onnx,
   model.tflite, manifest.json: upload it on the web dashboard
   (Mô hình quét đồng hồ), try a photo, then activate. Phones update by
   themselves (Wi-Fi, once a day, or when the scanner opens).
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
    & $py -m pip install -q 'ultralytics==8.4.220' onnx onnxruntime 'tensorflow-cpu==2.19.0' 'tf_keras==2.19.0' `
        'onnx2tf==1.27.10' 'sng4onnx>=1.0.1' 'onnx_graphsurgeon>=0.3.26' onnxsim ai-edge-litert psutil
}
$work = Join-Path $env:TEMP ('pinova-yolo-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $work | Out-Null
Copy-Item $pt (Join-Path $work 'model.pt')
$stage = Join-Path $work 'out'
$env:PYTHONIOENCODING = 'utf-8'
& $py (Join-Path $repo 'web\scripts\dashboard_model_export.py') (Join-Path $work 'model.pt') $stage --note $Note
$passed = $LASTEXITCODE -eq 0
$manifestPath = Join-Path $stage 'manifest.json'
if (-not (Test-Path $manifestPath)) { throw 'Export failed (no manifest).' }
$manifest = Get-Content $manifestPath -Raw | ConvertFrom-Json
$dist = Join-Path $repo ("web\models\dashboard_detector\dist\" + $manifest.version)
New-Item -ItemType Directory -Force $dist | Out-Null
Copy-Item (Join-Path $stage '*') $dist
Remove-Item -Recurse -Force $work
Write-Host ("Folder: {0}" -f $dist)
if (-not $passed) { Write-Warning 'Bench not passed: the server will not activate this version.' }
