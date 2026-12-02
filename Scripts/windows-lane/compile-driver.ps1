$gac = "C:\Windows\Microsoft.NET\assembly\GAC_MSIL"
foreach ($dll in @("UIAutomationClient", "UIAutomationTypes", "WindowsBase")) {
    $src = Get-ChildItem -Path "$gac\$dll" -Recurse -Filter "$dll.dll" -ErrorAction SilentlyContinue | Sort-Object { $_.Directory.Name } -Descending | Select-Object -First 1
    if ($src) { Copy-Item $src.FullName "C:\lane\$dll.dll" -Force }
}
"uia-dlls: $((Test-Path C:\lane\UIAutomationClient.dll), (Test-Path C:\lane\UIAutomationTypes.dll) -join ',')"
$csc = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
& $csc /nologo /target:exe /out:C:\lane\uiadriver.exe /r:C:\lane\UIAutomationClient.dll /r:C:\lane\UIAutomationTypes.dll /r:C:\lane\WindowsBase.dll /r:System.Windows.Forms.dll /r:System.Drawing.dll C:\lane\uiadriver.cs 2>&1 | Select-Object -First 4
if (Test-Path C:\lane\uiadriver.exe) { "compiled" } else { "compile-failed" }
