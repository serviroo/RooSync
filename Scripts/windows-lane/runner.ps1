& C:\lane\payload.ps1 *>&1 | Tee-Object -FilePath C:\lane\out.txt
"done" | Out-File C:\lane\done.txt -Encoding utf8
