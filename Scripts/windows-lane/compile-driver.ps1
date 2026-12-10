$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$gac = 'C:\Windows\Microsoft.NET\assembly\GAC_MSIL'
foreach ($dll in @('UIAutomationClient', 'UIAutomationTypes', 'WindowsBase')) {
    $src = Get-ChildItem -Path "$gac\$dll" -Recurse -Filter "$dll.dll" -ErrorAction SilentlyContinue | Sort-Object { $_.Directory.Name } -Descending | Select-Object -First 1
    if (-not $src) { throw "could not locate $dll in the GAC" }
    Copy-Item $src.FullName (Join-Path $Root "$dll.dll") -Force
}
$csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$compilerOut = & $csc /nologo /target:exe "/out:$(Join-Path $Root 'uiadriver.exe')" "/r:$(Join-Path $Root 'UIAutomationClient.dll')" "/r:$(Join-Path $Root 'UIAutomationTypes.dll')" "/r:$(Join-Path $Root 'WindowsBase.dll')" /r:System.Windows.Forms.dll /r:System.Drawing.dll (Join-Path $Root 'uiadriver.cs') 2>&1
if ($LASTEXITCODE -ne 0) { throw "driver compile failed with exit ${LASTEXITCODE}: $($compilerOut | Out-String)" }
if (-not (Test-Path (Join-Path $Root 'uiadriver.exe'))) { throw 'driver compile produced no binary' }
'compiled'
