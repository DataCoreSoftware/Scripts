
$repoPath = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$hardeningScript = Join-Path $repoPath "DcsHardeningTool.ps1"

& $hardeningScript -NonInteractive -ActionToRun Apply -OsHardeningProfile Auto -LocalRepositoryPath $repoPath