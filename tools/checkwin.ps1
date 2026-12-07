$r = Get-Process cmd,iloader-cli -ErrorAction SilentlyContinue |
     Select-Object Id,ProcessName,SessionId,MainWindowTitle
if ($r) { $r | Format-Table -AutoSize | Out-String -Width 200 } else { 'NONE' }
