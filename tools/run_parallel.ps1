# Run several Rigel-1 simulations in parallel (one process each) and wait.
# usage: powershell -File tools/run_parallel.ps1 -Runs "hello:24,primes:2" [-MaxCycles 4000000]
param(
    [string]$Runs,
    [int]$MaxCycles = 4000000
)
$root = Split-Path -Parent $PSScriptRoot
$logs = Join-Path $root 'build\runs'
New-Item -ItemType Directory -Force $logs | Out-Null
$python = (Get-Command python).Source
$procs = @()
foreach ($r in ($Runs -split '[,\s]+' | Where-Object { $_ })) {
    $t, $c = $r.Split(':')
    $log = Join-Path $logs "${t}_c$c.log"
    $argList = "tools/rigel.py sim $t --cores $c --max-cycles $MaxCycles"
    $p = Start-Process -FilePath $python -ArgumentList $argList -WorkingDirectory $root `
         -RedirectStandardOutput $log -RedirectStandardError "$log.err" -PassThru -NoNewWindow
    $procs += [pscustomobject]@{ Name = "${t}_c$c"; Proc = $p; Log = $log }
}
$procs | ForEach-Object { $_.Proc.WaitForExit() }
foreach ($x in $procs) {
    $res = Select-String -Path $x.Log -Pattern 'RESULT' -ErrorAction SilentlyContinue | Select-Object -Last 1
    $cyc = Select-String -Path $x.Log -Pattern '^\s*cycles\s*:' -ErrorAction SilentlyContinue | Select-Object -Last 1
    $ipc = Select-String -Path $x.Log -Pattern 'chip IPC' -ErrorAction SilentlyContinue | Select-Object -Last 1
    "{0,-16} {1,-34} {2,-28} {3}" -f $x.Name, ($(if ($res) { $res.Line.Trim() } else { 'no result' })), `
        ($(if ($cyc) { $cyc.Line.Trim() } else { '' })), ($(if ($ipc) { $ipc.Line.Trim() } else { '' }))
}
