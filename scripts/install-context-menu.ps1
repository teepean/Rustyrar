param(
    [Parameter(Mandatory = $false)]
    [string]$ExecutablePath = "",
    [ValidateNotNullOrEmpty()]
    [string]$Language = "auto"
)

$ErrorActionPreference = "Stop"

if ($Language -eq "auto") {
    $Language = [System.Globalization.CultureInfo]::CurrentUICulture.Name
    $settingsFile = Join-Path $env:LOCALAPPDATA 'RustyRAR\native_settings.json'
    if (Test-Path -LiteralPath $settingsFile) {
        try {
            $saved = (Get-Content -LiteralPath $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json).language
            if ($saved) { $Language = $saved }
        } catch { Write-Warning "Unable to read RustyRAR language preference." }
    }
}
$Language = $Language.Trim().ToLowerInvariant().Replace('_', '-')
if ($Language -match '^zh-(hant|tw|hk|mo)(-|$)') {
    $Language = 'zh-hant'
} elseif ($Language -match '^zh($|-)') {
    $Language = 'zh-hans'
} else {
    $Language = $Language.Split('-')[0]
}
$labels = switch ($Language) {
    "zh-hant" {
        @{ Compress = "使用 RustyRAR 壓縮"; Open = "以 RustyRAR 開啟"; Here = "解壓縮至此"; Folder = "解壓縮至資料夾" }
    }
    "zh-hans" {
        @{ Compress = "使用 RustyRAR 压缩"; Open = "用 RustyRAR 打开"; Here = "解压到当前位置"; Folder = "解压到文件夹" }
    }
    "es" { @{ Compress = "Comprimir con RustyRAR"; Open = "Abrir con RustyRAR"; Here = "Extraer aquí"; Folder = "Extraer en carpeta" } }
    "tr" { @{ Compress = "RustyRAR ile sıkıştır"; Open = "RustyRAR ile aç"; Here = "Buraya çıkar"; Folder = "Klasöre çıkar" } }
    "de" { @{ Compress = "Mit RustyRAR packen"; Open = "Mit RustyRAR öffnen"; Here = "Hier entpacken"; Folder = "In Ordner entpacken" } }
    "fr" { @{ Compress = "Compresser avec RustyRAR"; Open = "Ouvrir avec RustyRAR"; Here = "Extraire ici"; Folder = "Extraire dans un dossier" } }
    "pt" { @{ Compress = "Compactar com RustyRAR"; Open = "Abrir com RustyRAR"; Here = "Extrair aqui"; Folder = "Extrair em pasta" } }
    "ru" { @{ Compress = "Сжать в RustyRAR"; Open = "Открыть в RustyRAR"; Here = "Извлечь сюда"; Folder = "Извлечь в папку" } }
    "ja" { @{ Compress = "RustyRAR で圧縮"; Open = "RustyRAR で開く"; Here = "ここに解凍"; Folder = "フォルダに解凍" } }
    "id" { @{ Compress = "Kompres dengan RustyRAR"; Open = "Buka dengan RustyRAR"; Here = "Ekstrak di Sini"; Folder = "Ekstrak ke Folder" } }
    "uk" { @{ Compress = "Стиснути за допомогою RustyRAR"; Open = "Відкрити за допомогою RustyRAR"; Here = "Розпакувати тут"; Folder = "Розпакувати в папку" } }
    default {
        @{ Compress = "Compress with RustyRAR"; Open = "Open with RustyRAR"; Here = "Extract Here"; Folder = "Extract to Folder" }
    }
}

if ([string]::IsNullOrWhiteSpace($ExecutablePath)) {
    $candidates = @(
        (Join-Path $PSScriptRoot "..\target\release\rustyrar-desktop.exe"),
        (Join-Path $PSScriptRoot "..\target\debug\rustyrar-desktop.exe"),
        (Join-Path $PSScriptRoot "..\target\release\rustyrar.exe"),
        (Join-Path $PSScriptRoot "..\target\debug\rustyrar.exe")
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) {
            $ExecutablePath = (Resolve-Path -LiteralPath $c).Path
            break
        }
    }
}

if ([string]::IsNullOrWhiteSpace($ExecutablePath) -or -not (Test-Path -LiteralPath $ExecutablePath)) {
    throw "RustyRAR executable not found. Build the project first or pass -ExecutablePath."
}

# NSIS can launch 32-bit PowerShell. Explorer loads the x64 COM server.
$hkcu = [Microsoft.Win32.RegistryKey]::OpenBaseKey('CurrentUser', 'Registry64')
$legacy = [Microsoft.Win32.RegistryKey]::OpenBaseKey('CurrentUser', 'Registry32')
$legacy.DeleteSubKeyTree('Software\Classes\CLSID\{C805BCE1-7A91-4F84-9131-6BB667808F42}', $false)
$legacy.Dispose()
$icon = "$ExecutablePath,0"
$extensions = @(".zip", ".rar", ".7z", ".tar", ".gz", ".tgz", ".zst", ".001", ".r00")
$shellDll = Join-Path (Split-Path -Parent $ExecutablePath) "rustyrar_shell.dll"
$shellClass = "{C805BCE1-7A91-4F84-9131-6BB667808F42}"
$classKey = "Software\Classes\CLSID\$shellClass"
$dynamicFolder = (Test-Path -LiteralPath $shellDll)
if ($dynamicFolder) {
    $server = $hkcu.CreateSubKey("$classKey\InprocServer32", $true)
    $server.SetValue("", $shellDll)
    $server.SetValue("ThreadingModel", "Apartment")
    $server.Dispose()
    $settings = $hkcu.CreateSubKey("Software\RustyRAR", $true)
    $settings.SetValue("MenuLanguage", $Language)
    $settings.Dispose()
} else {
    $hkcu.DeleteSubKeyTree($classKey, $false)
}

function Set-ShellCommand([string]$subKey, [string]$label, [string]$cmd) {
    $key = $hkcu.CreateSubKey($subKey, $true)
    $key.SetValue("", $label)
    $key.SetValue("Icon", $icon)
    $key.Dispose()

    $cmdKey = $hkcu.CreateSubKey("$subKey\command", $true)
    $cmdKey.SetValue("", $cmd)
    $cmdKey.Dispose()
}

# Menu item inside a submenu: Explorer reads the label from MUIVerb.
function Set-SubMenuItem([string]$subKey, [string]$label, [string]$cmd) {
    $key = $hkcu.CreateSubKey($subKey, $true)
    $key.SetValue("MUIVerb", $label)
    $key.SetValue("Icon", $icon)
    $key.Dispose()

    $cmdKey = $hkcu.CreateSubKey("$subKey\command", $true)
    $cmdKey.SetValue("", $cmd)
    $cmdKey.Dispose()
}

# Remove the flat entries that versions before the submenu wrote.
$legacyKeys = @(
    "Software\Classes\*\shell\RustyRAR.Compress",
    "Software\Classes\Directory\shell\RustyRAR.Compress",
    "Software\Classes\*\shell\RustyRAR",
    "Software\Classes\Directory\shell\RustyRAR",
    "Software\Classes\Applications\rustyrar-desktop.exe\shell\RustyRAR.ExtractHere",
    "Software\Classes\Applications\rustyrar-desktop.exe\shell\RustyRAR.ExtractFolder"
)
foreach ($ext in $extensions) {
    $legacyKeys += "Software\Classes\SystemFileAssociations\$ext\shell\RustyRAR.Open"
    $legacyKeys += "Software\Classes\SystemFileAssociations\$ext\shell\RustyRAR.ExtractHere"
    $legacyKeys += "Software\Classes\SystemFileAssociations\$ext\shell\RustyRAR.ExtractFolder"
}
foreach ($k in $legacyKeys) {
    $hkcu.DeleteSubKeyTree($k, $false)
}

Set-ShellCommand "Software\Classes\*\shell\RustyRAR.Compress" $labels.Compress "`"$ExecutablePath`" create `"%1.zip`" `"%1`""
Set-ShellCommand "Software\Classes\Directory\shell\RustyRAR.Compress" $labels.Compress "`"$ExecutablePath`" create `"%1.zip`" `"%1`""

# Register in Windows native "Open with..." dialog for archive extensions
$appKey = $hkcu.CreateSubKey("Software\Classes\Applications\rustyrar-desktop.exe", $true)
$appKey.SetValue("FriendlyAppName", "RustyRAR")
$appKey.Dispose()
$appIcon = $hkcu.CreateSubKey("Software\Classes\Applications\rustyrar-desktop.exe\DefaultIcon", $true)
$appIcon.SetValue("", $icon)
$appIcon.Dispose()
$appCmd = $hkcu.CreateSubKey("Software\Classes\Applications\rustyrar-desktop.exe\shell\open\command", $true)
$appCmd.SetValue("", "`"$ExecutablePath`" `"%1`"")
$appCmd.Dispose()
$supKey = $hkcu.CreateSubKey("Software\Classes\Applications\rustyrar-desktop.exe\SupportedTypes", $true)

# Explorer also enumerates packaged commands in its classic menu.
$modern = $false
if ([Environment]::OSVersion.Version.Build -ge 22000) {
    try {
        $pkg = Get-AppxPackage -Name RustyRAR.ShellExtension -ErrorAction Stop
        $modern = $pkg -and ([version]$pkg.Version -ge [version]'1.0.0.1') -and ($pkg.Status -eq 'Ok')
    } catch { Write-Warning "Using the classic RustyRAR menu." }
}
foreach ($ext in $extensions) {
    $supKey.SetValue($ext, "")
    $menuKey = "Software\Classes\SystemFileAssociations\$ext\shell\RustyRAR"
    $menu = $hkcu.CreateSubKey($menuKey, $true)
    $menu.SetValue("MUIVerb", "RustyRAR")
    $menu.SetValue("Icon", $icon)
    $menu.SetValue("SubCommands", "")
    if ($modern) { $menu.SetValue("ProgrammaticAccessOnly", "") }
    else { $menu.DeleteValue("ProgrammaticAccessOnly", $false) }
    $menu.Dispose()

    Set-SubMenuItem "$menuKey\shell\open" $labels.Open "`"$ExecutablePath`" `"%1`""
    Set-SubMenuItem "$menuKey\shell\extract_here" $labels.Here "`"$ExecutablePath`" extract --here `"%1`""
    Set-SubMenuItem "$menuKey\shell\extract_folder" $labels.Folder "`"$ExecutablePath`" extract --to-folder `"%1`""
    $folderKey = $hkcu.OpenSubKey("$menuKey\shell\extract_folder", $true)
    if ($dynamicFolder) {
        $folderKey.DeleteValue("MUIVerb", $false)
        $folderKey.SetValue("ExplorerCommandHandler", $shellClass)
    } else {
        $folderKey.DeleteValue("ExplorerCommandHandler", $false)
    }
    $folderKey.Dispose()
}
$supKey.Dispose()

# One file type per extension. Windows Settings > Default apps lists only apps
# that have these keys, and the icon shows after the user picks RustyRAR.
foreach ($ext in $extensions) {
    $progId = "RustyRAR$ext"
    $base = "Software\Classes\$progId"
    $typeKey = $hkcu.CreateSubKey($base, $true)
    $typeKey.SetValue("", "$progId archive")
    $typeKey.Dispose()
    $typeIcon = $hkcu.CreateSubKey("$base\DefaultIcon", $true)
    $typeIcon.SetValue("", $icon)
    $typeIcon.Dispose()
    $typeCmd = $hkcu.CreateSubKey("$base\shell\open\command", $true)
    $typeCmd.SetValue("", "`"$ExecutablePath`" `"%1`"")
    $typeCmd.Dispose()

    # Offer RustyRAR in "Open with" without changing the current default.
    $offer = $hkcu.CreateSubKey("Software\Classes\$ext\OpenWithProgids", $true)
    $offer.SetValue($progId, "")
    $offer.Dispose()
}

$registered = $hkcu.CreateSubKey("Software\RegisteredApplications", $true)
$registered.SetValue("RustyRAR", "Software\RustyRAR\Capabilities")
$registered.Dispose()
$caps = $hkcu.CreateSubKey("Software\RustyRAR\Capabilities", $true)
$caps.SetValue("ApplicationName", "RustyRAR")
$caps.SetValue("ApplicationDescription", "RustyRAR archive manager")
$caps.Dispose()
$fileTypes = $hkcu.CreateSubKey("Software\RustyRAR\Capabilities\FileAssociations", $true)
foreach ($ext in $extensions) {
    $fileTypes.SetValue($ext, "RustyRAR$ext")
}
$fileTypes.Dispose()

Write-Host "Registered the RustyRAR submenu, file types and Open With entries under HKCU using $ExecutablePath"
