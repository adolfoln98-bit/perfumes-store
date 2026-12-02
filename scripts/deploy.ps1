param(
    [string]$ImageTag
)

$ErrorActionPreference = "Stop"


# ============================================================
# CONFIGURACION DEL DESPLIEGUE
# ============================================================

$ProjectRoot = Split-Path -Parent $PSScriptRoot

$ComposeFile = Join-Path $ProjectRoot "compose.prod.yaml"
$EnvFile = Join-Path $ProjectRoot ".env.deploy"

$ImageTagOriginal = [Environment]::GetEnvironmentVariable("IMAGE_TAG", "Process")

$DirectorioCambiado = $false
$ActualizacionIniciada = $false
$ImagenAnterior = $null
$TagAnterior = $null
$MismaImagen = $false


# ============================================================
# COMPROBACION DE SALUD DE FASTAPI
# ============================================================

function Test-ApiHealth {
    $MaxIntentos = 10
    $EsperaSegundos = 3

    for ($Intento = 1; $Intento -le $MaxIntentos; $Intento++) {
        try {
            $Response = Invoke-RestMethod `
                -Uri "http://localhost:8001/api/health/live" `
                -Method Get `
                -TimeoutSec 5

            if ($Response.status -eq "ok") {
                return $true
            }
        }
        catch {
            # Los errores de conexion durante el arranque
            # se gestionan mediante reintentos.
        }

        Write-Host "Intento $Intento de ${MaxIntentos}: FastAPI todavia no esta saludable."

        if ($Intento -lt $MaxIntentos) {
            Start-Sleep -Seconds $EsperaSegundos
        }
    }

    return $false
}


# ============================================================
# RECUPERACION DE LA VERSION ANTERIOR
# ============================================================

function Restore-PreviousImage {
    param(
        [Parameter(Mandatory = $true)]
        [string]$TagAnterior
    )

    # El rollback restaura exclusivamente la imagen de FastAPI.
    # Requiere compatibilidad con el esquema actual de PostgreSQL.

    Write-Host "Iniciando rollback a la version $TagAnterior..."

    Write-Warning "El rollback no revierte las migraciones de PostgreSQL."

    $env:IMAGE_TAG = $TagAnterior

    docker compose --env-file $EnvFile -f $ComposeFile up -d --no-deps --no-build --force-recreate api

    if ($LASTEXITCODE -ne 0) {
        throw "No se ha podido restaurar el contenedor anterior."
    }

    Write-Host "Contenedor anterior restaurado."
    Write-Host "Comprobando salud de FastAPI tras el rollback..."

    if (-not (Test-ApiHealth)) {
        throw "El rollback ha fallado: FastAPI no responde correctamente."
    }

    Write-Host "Rollback completado. FastAPI responde correctamente."
}


# ============================================================
# PROCESO PRINCIPAL DE DESPLIEGUE
# ============================================================

Write-Host "Iniciando despliegue de Perfumes Store..."

try {

    # --------------------------------------------------------
    # Seleccion de version y validacion del entorno
    # --------------------------------------------------------

    if ($ImageTag) {
        $env:IMAGE_TAG = $ImageTag
        Write-Host "Version seleccionada: $ImageTag"
    }

    if (-not (Test-Path -Path $ComposeFile -PathType Leaf)) {
        throw "No se encuentra el archivo Compose: $ComposeFile"
    }

    if (-not (Test-Path -Path $EnvFile -PathType Leaf)) {
        throw "No se encuentra el archivo de entorno: $EnvFile"
    }

    Push-Location -Path $ProjectRoot
    $DirectorioCambiado = $true

    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        throw "Docker no esta instalado o no se encuentra en el PATH."
    }

    docker info --format '{{.ServerVersion}}' | Out-Null

    if ($LASTEXITCODE -ne 0) {
        throw "No se puede conectar con Docker Engine. Comprueba que Docker Desktop esta iniciado."
    }

    Write-Host "Docker disponible y funcionando."


    # --------------------------------------------------------
    # Validacion de Docker Compose e identificacion de imagen
    # --------------------------------------------------------

    Write-Host "Validando configuracion de Docker Compose..."

    docker compose --env-file $EnvFile -f $ComposeFile config --quiet

    if ($LASTEXITCODE -ne 0) {
        throw "La configuracion de Docker Compose no es valida."
    }

    Write-Host "Configuracion de Docker Compose valida."

    $ConfiguracionJson = docker compose --env-file $EnvFile -f $ComposeFile config --format json

    if ($LASTEXITCODE -ne 0) {
        throw "No se ha podido obtener la configuracion de Docker Compose."
    }

    $Configuracion = $ConfiguracionJson | ConvertFrom-Json
    $ImagenNueva = $Configuracion.services.api.image

    if (-not $ImagenNueva) {
        throw "No se ha podido identificar la imagen seleccionada."
    }

    Write-Host "Imagen seleccionada para el despliegue: $ImagenNueva"


    # --------------------------------------------------------
    # Identificacion de la version actualmente desplegada
    # --------------------------------------------------------

    Write-Host "Identificando imagen actual de FastAPI..."

    $ContenedorAnterior = docker compose --env-file $EnvFile -f $ComposeFile ps -a -q api

    if ($LASTEXITCODE -ne 0) {
        throw "No se ha podido consultar el contenedor de FastAPI."
    }

    if ($ContenedorAnterior) {
        $ImagenAnterior = docker inspect $ContenedorAnterior --format '{{.Config.Image}}'

        if ($LASTEXITCODE -ne 0) {
            throw "No se ha podido identificar la imagen actual de FastAPI."
        }

        # El rollback utiliza etiquetas de imagen asociadas a commits.
        if ($ImagenAnterior -match '^ghcr\.io/adolfoln98-bit/perfumes-store:([a-fA-F0-9]{40})$') {
            $TagAnterior = $Matches[1]
        }
        else {
            Write-Warning "La imagen anterior no tiene una etiqueta SHA valida para el rollback."
        }

        Write-Host "Imagen anterior: $ImagenAnterior"
        Write-Host "Version anterior: $TagAnterior"

        $MismaImagen = $ImagenAnterior -eq $ImagenNueva

        if ($MismaImagen) {
            Write-Host "Aviso: la imagen actual y la seleccionada son iguales."
        }
    }
    else {
        Write-Host "Primer despliegue: no existe un contenedor anterior."
    }


    # --------------------------------------------------------
    # Descarga de la imagen desde GHCR
    # --------------------------------------------------------

    Write-Host "Descargando imagen de Perfumes Store desde GHCR..."

    docker compose --env-file $EnvFile -f $ComposeFile pull api

    if ($LASTEXITCODE -ne 0) {
        throw "No se ha podido descargar la imagen Docker desde GHCR."
    }

    Write-Host "Imagen Docker descargada correctamente."


    # --------------------------------------------------------
    # Preparacion de PostgreSQL
    # --------------------------------------------------------

    Write-Host "Preparando PostgreSQL..."

    docker compose --env-file $EnvFile -f $ComposeFile up -d --no-build --wait --wait-timeout 60 db

    if ($LASTEXITCODE -ne 0) {
        throw "No se ha podido iniciar PostgreSQL o no ha superado su comprobacion de salud."
    }

    Write-Host "PostgreSQL iniciado y saludable."


    # --------------------------------------------------------
    # Migraciones de la base de datos
    # --------------------------------------------------------

    Write-Host "Comprobando version actual de la base de datos..."

    docker compose --env-file $EnvFile -f $ComposeFile --profile migration run --rm --no-deps migrations alembic -x prod=true current

    if ($LASTEXITCODE -ne 0) {
        throw "No se ha podido consultar la version actual de Alembic."
    }

    Write-Host "Version de Alembic consultada correctamente."

    Write-Host "Aplicando migraciones pendientes..."

    docker compose --env-file $EnvFile -f $ComposeFile --profile migration run --rm --no-deps migrations alembic -x prod=true upgrade head

    if ($LASTEXITCODE -ne 0) {
        throw "Error al aplicar las migraciones de Alembic. Despliegue detenido."
    }

    Write-Host "Migraciones aplicadas correctamente."


    # --------------------------------------------------------
    # Actualizacion del contenedor de FastAPI
    # --------------------------------------------------------

    Write-Host "Actualizando contenedor de FastAPI..."

    # A partir de este punto, un fallo puede requerir un rollback.
    $ActualizacionIniciada = $true

    docker compose --env-file $EnvFile -f $ComposeFile up -d --no-deps --no-build --force-recreate api

    if ($LASTEXITCODE -ne 0) {
        throw "Error al actualizar el contenedor de FastAPI."
    }

    Write-Host "Contenedor de FastAPI actualizado."


    # --------------------------------------------------------
    # Verificacion del despliegue
    # --------------------------------------------------------

    Write-Host "Comprobando estado de FastAPI..."

    if (-not (Test-ApiHealth)) {
        throw "FastAPI no ha superado la comprobacion de salud."
    }

    Write-Host "FastAPI responde correctamente."
    Write-Host "Despliegue completado correctamente." -ForegroundColor Green
}


# ============================================================
# GESTION DE ERRORES Y ROLLBACK
# ============================================================

catch {
    $ErrorOriginal = $_

    Write-Host "Error durante el despliegue: $ErrorOriginal" -ForegroundColor Red

    if ($ActualizacionIniciada) {
        if ($MismaImagen) {
            Write-Warning "Rollback omitido: la imagen anterior y la nueva son iguales."
        }
        elseif (-not $TagAnterior) {
            Write-Warning "Rollback no disponible: no existe una version anterior valida."
        }
        else {
            Write-Host "Intentando recuperar la version anterior..."

            try {
                Restore-PreviousImage -TagAnterior $TagAnterior
            }
            catch {
                Write-Host "ERROR: El rollback tambien ha fallado: $_" -ForegroundColor Red
            }
        }
    }

    # El despliegue original debe notificarse como fallido,
    # incluso cuando el rollback se completa correctamente.
    throw $ErrorOriginal
}


# ============================================================
# RESTAURACION DEL ENTORNO DE EJECUCION
# ============================================================

finally {
    if ($null -eq $ImageTagOriginal) {
        Remove-Item Env:IMAGE_TAG -ErrorAction SilentlyContinue
    }
    else {
        $env:IMAGE_TAG = $ImageTagOriginal
    }

    Write-Host "Variable IMAGE_TAG restaurada."

    if ($DirectorioCambiado) {
        Pop-Location
    }
}