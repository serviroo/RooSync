if (Test-Path C:\lane\out.txt) { Get-Content C:\lane\out.txt -ErrorAction SilentlyContinue }
if (Test-Path C:\lane\done.txt) { "==LANES-DONE==" } else { "==STILL-RUNNING==" }
