
$repoPath = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$hardeningScript = Join-Path $repoPath "DcsHardeningTool.ps1"

& $hardeningScript -NonInteractive -ActionToRun Audit -OsHardeningProfile Auto -LocalRepositoryPath $repoPath