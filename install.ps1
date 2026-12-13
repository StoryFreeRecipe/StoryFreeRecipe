$ErrorActionPreference = 'Stop'
Set-Location 'C:\src\story_free_recipe_mobile'
function Read-Normalized($path) { return ([System.IO.File]::ReadAllText((Resolve-Path $path).Path) -replace "`r`n", "`n").Trim() }
foreach ($name in @('main','library')) {
 if ((Read-Normalized "lib\$name.dart") -cne (Read-Normalized "$PSScriptRoot\previous-$name.txt")) { throw "Source differs from approved v0.3.3 ($name.dart). No changes made." }
}
$backup = "backup-v034a-$(Get-Date -Format yyyyMMdd-HHmmss)"
New-Item -ItemType Directory $backup | Out-Null
foreach ($name in @('main','library')) { Copy-Item "lib\$name.dart" $backup }
foreach ($name in @('main','library')) { Copy-Item "$PSScriptRoot\$name.dart" "lib\$name.dart" -Force }
Write-Host "Backup: $backup. Only main.dart and library.dart changed."
flutter analyze lib
