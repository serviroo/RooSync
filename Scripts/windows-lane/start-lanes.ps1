Remove-Item C:\lane\done.txt -ErrorAction SilentlyContinue
Remove-Item C:\lane\out.txt -ErrorAction SilentlyContinue
schtasks /run /tn RooSyncLane | Out-Null
"lanes-triggered"
