<#
    LoginCam.ps1
    -Install          -> Instala dependencias y crea la tarea programada para el usuario actual
    -Uninstall        -> Elimina la tarea programada y (opcional) borra carpetas
    -Capture          -> Captura una foto ahora mismo (test manual)
    -Camera "Nombre"  -> Fuerza el uso de una cámara específica (tal como la lista FFmpeg)
    -KeepZip          -> (opcional) No borra el ZIP descargado de ffmpeg para depurar
#>

param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Capture,
    [string]$Camera,
    [switch]$KeepZip
)

# --- Config básica ---
$AppRoot   = "C:\ProgramData\LoginCam"
$BinDir    = Join-Path $AppRoot "bin"
$CapDir    = Join-Path $AppRoot "captures"
$LogFile   = Join-Path $AppRoot "login-cam.log"
$CfgFile   = Join-Path $AppRoot "config.json"
$FfExe     = Join-Path $BinDir  "ffmpeg.exe"
$TaskName  = "LoginCam-FotoAlIniciarSesion"
$FfmpegZip = Join-Path $env:TEMP "ffmpeg-release-essentials.zip"
$FfmpegUrl = "https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip" # build oficial (ZIP)

# --- Helpers ---
function Write-Log($msg) {
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $line = "[$ts] $msg"
    Write-Host $line
    try {
        New-Item -ItemType Directory -Force -Path $AppRoot | Out-Null
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    } catch { }
}

function Ensure-Dirs {
    New-Item -ItemType Directory -Force -Path $AppRoot,$BinDir,$CapDir | Out-Null
}

function Ensure-FFmpeg {
    if (Test-Path $FfExe) {
        Write-Log "FFmpeg ya presente: $FfExe"
        return
    }
    
    # Verificar permisos de escritura
    try {
        Test-Path $AppRoot -PathType Container | Out-Null
        New-Item -ItemType Directory -Force -Path $AppRoot | Out-Null
    } catch {
        throw "No tengo permisos para escribir en $AppRoot. Ejecutá como administrador."
    }
    
    Write-Log "Descargando FFmpeg desde $FfmpegUrl ..."
    try {
        $webClient = New-Object System.Net.WebClient
        $webClient.DownloadFile($FfmpegUrl, $FfmpegZip)
        $webClient.Dispose()
    } catch {
        throw "No pude descargar FFmpeg: $($_.Exception.Message)"
    }

    $TmpExtract = Join-Path $env:TEMP ("ffmpeg_" + (Get-Random))
    New-Item -ItemType Directory -Force -Path $TmpExtract | Out-Null
    Write-Log "Descomprimiendo FFmpeg ..."
    try {
        Expand-Archive -Path $FfmpegZip -DestinationPath $TmpExtract -Force
    } catch {
        throw "No pude descomprimir FFmpeg (¿tenés permisos? ¿ZIP corrupto?): $($_.Exception.Message)"
    }

    $ff = Get-ChildItem -Path $TmpExtract -Recurse -Filter "ffmpeg.exe" | Select-Object -First 1
    if (-not $ff) { throw "No encontré ffmpeg.exe en el ZIP." }

    Copy-Item $ff.FullName -Destination $FfExe -Force
    Write-Log "FFmpeg instalado en $FfExe"

    if (-not $KeepZip) { Remove-Item $FfmpegZip -ErrorAction SilentlyContinue }
    Remove-Item $TmpExtract -Recurse -Force -ErrorAction SilentlyContinue
}

function Save-Config($camName) {
    $obj = @{ CameraName = $camName }
    $obj | ConvertTo-Json | Set-Content -Path $CfgFile -Encoding UTF8
}

function Load-Config {
    if (Test-Path $CfgFile) {
        try {
            return Get-Content $CfgFile -Raw | ConvertFrom-Json
        } catch { }
    }
    return $null
}

function Detect-Camera {
    # Si el usuario pasó -Camera, usar eso
    if ($Camera) {
        Write-Log "Usando cámara provista por parámetro: $Camera"
        Save-Config $Camera
        return $Camera
    }

    # Si hay config previa, usarla
    $cfg = Load-Config
    if ($cfg -and $cfg.CameraName) {
        Write-Log "Usando cámara desde config: $($cfg.CameraName)"
        return $cfg.CameraName
    }

    # Caso contrario: listar dispositivos de video con FFmpeg y elegir el primero
    Write-Log "Detectando cámaras con FFmpeg ..."
    try {
        $listOutput = & $FfExe -f dshow -list_devices true -i dummy 2>&1
        # Convertir la salida a string si es necesario
        if ($listOutput -is [array]) {
            $outputString = $listOutput -join "`n"
        } else {
            $outputString = $listOutput.ToString()
        }
        
        # Buscar dispositivos de video - FFmpeg lista los dispositivos directamente
        $lines = $outputString -split "`r?`n"
        $candidates = @()
        
        # Buscar líneas que contengan "(video)" para identificar cámaras
        foreach ($line in $lines) {
            if ($line -match '"([^"]+)"\s+\(video\)') {
                $candidates += $Matches[1]
                Write-Log "Cámara encontrada: $($Matches[1])"
            }
        }

        if ($candidates.Count -eq 0) { 
            Write-Log "Salida de FFmpeg: $outputString"
            throw "No se detectaron cámaras. ¿Está conectada/habilitada?" 
        }

        $chosen = $candidates[0]
        Write-Log "Cámara seleccionada: $chosen"
        Save-Config $chosen
        return $chosen
    }
    catch {
        Write-Log "Error al detectar cámaras: $($_.Exception.Message)"
        throw "Error al detectar cámaras: $($_.Exception.Message)"
    }
}

function Capture-Photo($reason="manual") {
    Ensure-Dirs
    Ensure-FFmpeg
    $cam = Detect-Camera
    $ts  = Get-Date -Format "yyyyMMdd_HHmmss"
    
    # Determinar el tipo de evento basado en el contexto
    $eventType = $reason
    if ($reason -eq "logon") {
        # Verificar si es realmente un logon o un unlock
        $recentUnlockEvents = Get-WinEvent -FilterHashtable @{LogName='Security'; ID=4801; StartTime=(Get-Date).AddMinutes(-2)} -MaxEvents 1 -ErrorAction SilentlyContinue
        if ($recentUnlockEvents) {
            $eventType = "unlock"
        }
    }
    
    $out = Join-Path $CapDir ("${eventType}_${ts}.jpg")
    Write-Log "Capturando foto ($eventType) desde '$cam' -> $out"

    # Tomar 1 frame de la cámara
    $cmd = @(
        "-y",                         # sobreescribir
        "-f","dshow",
        "-i","video=$([string]::Format('""{0}""',$cam))",
        "-frames:v","1",
        "-update","1",                # Escribir un solo archivo de imagen
        "-loglevel","error",          # Solo mostrar errores
        $out
    )

    $proc = Start-Process -FilePath $FfExe -ArgumentList $cmd -NoNewWindow -PassThru -Wait
    if ($proc.ExitCode -ne 0 -or -not (Test-Path $out)) {
        throw "FFmpeg falló (exit $($proc.ExitCode)). Revisá $LogFile para detalles."
    }
    Write-Log "OK capturado: $out"
    return $out
}

function Install-Task {
    Ensure-Dirs
    Ensure-FFmpeg

    # Verificar si somos administrador
    $currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    $isAdmin = $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    
    if (-not $isAdmin) {
        throw "Para instalar la tarea programada necesitas ejecutar PowerShell como administrador."
    }

    # Acción: ejecutar este mismo script con -Capture
    $ps = (Get-Command powershell.exe).Source
    $scriptPath = $MyInvocation.MyCommand.Path

    $action = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$scriptPath`" -Capture"
    
    # Crear trigger para login
    $triggerLogon = New-ScheduledTaskTrigger -AtLogOn -User $env:UserName
    
    $principal = New-ScheduledTaskPrincipal -UserId $env:UserName -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

    # Si ya existe, reemplazar
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }

    try {
        # Crear la tarea con el trigger de logon
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggerLogon -Principal $principal -Settings $settings | Out-Null
        
        # Ahora modificar la tarea para agregar el trigger de unlock usando schtasks
        $schtasksCmd = "schtasks.exe"
        $xmlFile = Join-Path $env:TEMP "LoginCam_Task.xml"
        
        # Exportar la tarea actual
        & $schtasksCmd /Query /TN $TaskName /XML | Out-File -FilePath $xmlFile -Encoding UTF8
        
        # Leer el XML y agregar el trigger de unlock
        $taskXml = Get-Content $xmlFile -Raw
        
        # Crear el trigger de unlock XML
        $unlockTriggerXml = @"
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="Security"&gt;&lt;Select Path="Security"&gt;*[System[EventID=4801 and TimeCreated[timediff(@SystemTime) &amp;lt;= 30000]]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
"@
        
        # Buscar el cierre de </Triggers> e insertar el nuevo trigger antes
        if ($taskXml -match '</Triggers>') {
            $taskXml = $taskXml -replace '</Triggers>', "$unlockTriggerXml`n  </Triggers>"
            
            # Guardar el XML modificado
            $taskXml | Out-File -FilePath $xmlFile -Encoding UTF8
            
            # Eliminar la tarea actual y recrear con el XML modificado
            & $schtasksCmd /Delete /TN $TaskName /F | Out-Null
            & $schtasksCmd /Create /TN $TaskName /XML $xmlFile | Out-Null
            
            Write-Log "Tarea programada creada: $TaskName (usuario: $env:UserName)"
            Write-Log "Triggers configurados: Login + Desbloqueo de sesión (Event ID 4801)"
        } else {
            Write-Log "No se pudo modificar el XML de la tarea. Usando solo trigger de login."
        }
        
        # Limpiar archivo temporal
        Remove-Item $xmlFile -ErrorAction SilentlyContinue
        
    } catch {
        Write-Log "Error al configurar triggers avanzados: $($_.Exception.Message)"
        Write-Log "La tarea funcionará solo para login, no para desbloqueo."
    }
}

function Uninstall-Task {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false | Out-Null
        Write-Log "Tarea programada eliminada: $TaskName"
    } else {
        Write-Log "No había tarea programada $TaskName"
    }
}

# --- Flujo principal ---
try {
    if ($Install) {
        Install-Task
        Write-Host "`nListo: la PC sacará una foto en cada inicio de sesión Y desbloqueo del usuario '$env:UserName'."
        Write-Host "Tipos de captura configurados:"
        Write-Host "   • Al iniciar sesión (logon_YYYYMMDD_HHMMSS.jpg)"
        Write-Host "   • Al desbloquear pantalla (unlock_YYYYMMDD_HHMMSS.jpg)"
        Write-Host "`nPro tip: probá ahora con: powershell -File `"$($MyInvocation.MyCommand.Path)`" -Capture"
        exit 0
    }
    elseif ($Uninstall) {
        Uninstall-Task
        Write-Host "Desinstalado ✅"
        exit 0
    }
    elseif ($Capture) {
        $photo = Capture-Photo -reason "logon"
        Write-Host "Captura OK: $photo"
        exit 0
    }
    else {
        # Sin parámetros: hacer un test de captura inmediata
        $photo = Capture-Photo -reason "manual"
        Write-Host "Captura OK (test): $photo"
        exit 0
    }
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    Write-Error $_.Exception.Message
    exit 1
}
