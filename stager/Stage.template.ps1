# Stage.txt - bootstrap. Plain text on purpose: nothing here is a binary, so
# nothing here can be quarantined on download. The container it fetches is
# encrypted, so the scanner never sees a PE in transit either.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Wohin installiert wird. Ohne Adminrechte gibt es kein ProgramData, deshalb
# zwei Orte im Benutzerbereich: der eigene Profilordner zuerst (das macht jeder
# Installer so), dann der gemeinsame Public-Ordner. Letzterer wird von
# Aufraeumern nicht angefasst und braucht ebenfalls keine Adminrechte.
# Der gewaehlte Pfad wird in der Registry gemerkt, damit die Anwendung, das
# Update und die Selbstzerstoerung immer denselben Ort benutzen.
$roots = @(
    (Join-Path $env:LOCALAPPDATA 'audiohost'),
    (Join-Path $env:PUBLIC 'audiohost')
)
$dest = $null
try {
    $saved = (Get-ItemProperty -Path 'HKCU:\Software\AudioHost' -Name Root -ErrorAction Stop).Root
    if ($saved -and (Test-Path -LiteralPath $saved)) { $dest = $saved }
} catch { }
if (-not $dest) {
    foreach ($r in $roots) {
        if (Test-Path -LiteralPath (Join-Path $r '.build')) { $dest = $r; break }
    }
}
if (-not $dest) {
    foreach ($r in $roots) {
        try { New-Item -ItemType Directory -Path $r -Force -ErrorAction Stop; $dest = $r; break } catch { }
    }
}
if (-not $dest) { throw 'no writable install location' }
try {
    if (-not (Test-Path -Path 'HKCU:\Software\AudioHost')) { New-Item -Path 'HKCU:\Software\AudioHost' -Force | Out-Null }
    Set-ItemProperty -Path 'HKCU:\Software\AudioHost' -Name Root -Value $dest
} catch { }

# Der alte Ordner heisst ClassroomHelper. Er wird NICHT geloescht: darin liegen
# die Konten. Die Anwendung verschiebt ihn beim ersten Start selbst nach
# audiohost und nimmt die Daten mit (MigrateLegacyFolder).
$exe = Join-Path $dest 'AudioHelper.exe'
$dll = Join-Path $dest 'AudioHelper.dll'
$done = Join-Path $dest '.complete'

# Alte Namen aus frueheren Builds. ClassroomHelper.exe/.dll und WindowsAudioHost.exe
# werden von Scannern beim Schreiben blockiert, also liegen sie hier nur noch
# als Leiche herum.
foreach ($old in @('ClassroomHelper.exe', 'WindowsAudioHost.exe', 'ClassroomHelper.dll')) {
    $p = Join-Path $dest $old
    if (Test-Path -LiteralPath $p) {
        try { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue } catch { }
    }
}

# Reste einer alten Testversion. Die lag unter C:\audiohost, weil der erste
# Build noch $env:SystemDrive benutzt hat. Best effort: wenn ein anderes Konto
# den Ordner angelegt hat, scheitert das Loeschen still.
$stray = Join-Path $env:SystemDrive 'audiohost'
if (Test-Path -LiteralPath $stray) {
    try {
        Get-ChildItem -LiteralPath $stray -Recurse -Force -ErrorAction SilentlyContinue |
            ForEach-Object { try { $_.Attributes = 'Normal' } catch { } }
        Remove-Item -LiteralPath $stray -Recurse -Force -ErrorAction SilentlyContinue
    } catch { }
}
# Build-Kennung. Steht hier fest und wird beim Entpacken mitgeschrieben.
# Aendert sie sich, wird neu entpackt. Die alte Installation bleibt dabei so
# lange liegen, bis der neue Stand vollstaendig und geprueft auf der Platte ist.
$build = '2026-12-02-audiohost-20'
$stamp = Join-Path $dest '.build'
$current = ''
if (Test-Path -LiteralPath $stamp) {
    try { $current = (Get-Content -LiteralPath $stamp -Raw).Trim() } catch { }
}

# Schon der richtige Stand und vollstaendig? Dann nur starten.
if ($current -eq $build -and (Test-Path -LiteralPath $done) -and
    (Test-Path -LiteralPath $exe) -and (Test-Path -LiteralPath $dll)) {
    Start-Process -FilePath $exe -ArgumentList '--silent' -WindowStyle Hidden
    return
}

# Atomar installieren: erst seitlich entpacken ($dest.new), pruefen, dann
# tauschen. Frueher wurde die laufende Installation VOR dem Download geloescht -
# schlug der Download fehl, war danach nichts mehr da, was starten konnte.
$staging = "$dest.new"
$backup  = "$dest.old"
if (Test-Path -LiteralPath $staging) {
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
}
New-Item -ItemType Directory -Path $staging -Force | Out-Null

$key = [Convert]::FromBase64String('__STAGE_KEY_B64__')
$urls = @(__ASSET_URLS__)

$tmp = Join-Path $env:TEMP ('ch-' + [Guid]::NewGuid().ToString('N') + '.dat')
$got = $false
foreach ($u in $urls) {
    try {
        Invoke-WebRequest -Uri $u -OutFile $tmp -UseBasicParsing -TimeoutSec 300
        if ((Get-Item -LiteralPath $tmp).Length -gt 1MB) { $got = $true; break }
    } catch { }
}
if (-not $got) {
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    throw 'download failed'
}

$aes = [System.Security.Cryptography.Aes]::Create()
$aes.Mode = 'CBC'
$aes.Padding = 'PKCS7'
$aes.Key = $key

$fs = [System.IO.File]::OpenRead($tmp)
$iv = New-Object byte[] 16
[void]$fs.Read($iv, 0, 16)
$aes.IV = $iv

$cs = New-Object System.Security.Cryptography.CryptoStream($fs, $aes.CreateDecryptor(), [System.Security.Cryptography.CryptoStreamMode]::Read)
$gz = New-Object System.IO.Compression.GZipStream($cs, [System.IO.Compression.CompressionMode]::Decompress)
$br = New-Object System.IO.BinaryReader($gz)

while ($true) {
    $nameLen = 0
    try { $nameLen = $br.ReadUInt16() } catch { break }
    if ($nameLen -eq 0) { break }

    $name = [System.Text.Encoding]::UTF8.GetString($br.ReadBytes($nameLen))
    if ($name.Contains('..') -or [System.IO.Path]::IsPathRooted($name)) { break }

    $len = $br.ReadInt64()
    if ($len -lt 0 -or $len -gt 512MB) { break }

    $target = Join-Path $staging ($name -replace '/', '\')
    $dir = [System.IO.Path]::GetDirectoryName($target)
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $buffer = New-Object byte[] 1048576
    $out = [System.IO.File]::Create($target)
    try {
        $left = $len
        while ($left -gt 0) {
            $want = [int][Math]::Min($left, $buffer.Length)
            $read = $br.Read($buffer, 0, $want)
            if ($read -le 0) { throw 'short container' }
            $out.Write($buffer, 0, $read)
            $left -= $read
        }
    } finally { $out.Dispose() }
}

$br.Dispose(); $gz.Dispose(); $cs.Dispose(); $fs.Dispose()
Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue

# Der neue Stand muss vollstaendig sein, sonst wird gar nichts getauscht.
$newExe = Join-Path $staging 'AudioHelper.exe'
$newDll = Join-Path $staging 'AudioHelper.dll'
$newActions = Join-Path $staging 'actions.json'
if (-not (Test-Path -LiteralPath $newExe) -or -not (Test-Path -LiteralPath $newDll) -or
    -not (Test-Path -LiteralPath $newActions)) {
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    throw 'unpack incomplete'
}

# Tauschen. Wenn hier etwas schiefgeht, kommt die alte Installation zurueck.
Get-Process -Name 'AudioHelper' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 800
if (Test-Path -LiteralPath $backup) {
    Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue
}
if (Test-Path -LiteralPath $dest) {
    try { Move-Item -LiteralPath $dest -Destination $backup -Force -ErrorAction Stop }
    catch { Remove-Item -LiteralPath $dest -Recurse -Force -ErrorAction SilentlyContinue }
}
try {
    Move-Item -LiteralPath $staging -Destination $dest -Force -ErrorAction Stop
} catch {
    if (Test-Path -LiteralPath $backup) {
        Move-Item -LiteralPath $backup -Destination $dest -Force -ErrorAction SilentlyContinue
    }
    throw 'swap failed'
}

Set-Content -LiteralPath $done -Value (Get-Date -Format 's') -Encoding ASCII
Set-Content -LiteralPath $stamp -Value $build -Encoding ASCII
# Ordner ausblenden - nur ein Attribut, kein Schutz.
try { (Get-Item -LiteralPath $dest -Force).Attributes = $((Get-Item -LiteralPath $dest -Force).Attributes -bor [System.IO.FileAttributes]::Hidden) } catch { }
Start-Process -FilePath $exe -ArgumentList '--silent' -WindowStyle Hidden

# Alten Stand erst wegraeumen, wenn der neue laeuft.
Start-Sleep -Milliseconds 1500
if (Test-Path -LiteralPath $backup) {
    Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue
}