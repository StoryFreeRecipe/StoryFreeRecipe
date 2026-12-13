$ErrorActionPreference = 'Stop'
Set-Location 'C:\src\story_free_recipe_mobile'
$backup = Get-ChildItem -Directory -Filter 'backup-v034a-*' | Sort-Object Name -Descending | Select-Object -First 1
if (!$backup) { throw 'Backup not found' }
foreach ($name in @('main','library')) { if (!(Test-Path (Join-Path $backup.FullName "$name.dart"))) { throw 'Incomplete backup' } }
foreach ($name in @('main','library')) { Copy-Item (Join-Path $backup.FullName "$name.dart") "lib\$name.dart" -Force }
Write-Host 'Restored v0.3.3 source files.'
