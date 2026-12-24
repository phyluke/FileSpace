$ErrorActionPreference = 'Stop'

$projectRoot = $PSScriptRoot
$keystorePath = Join-Path $projectRoot 'android\app\signing\filespace-own-release.jks'
$propertiesPath = Join-Path $projectRoot 'android\key.properties'

if (-not (Test-Path -LiteralPath $keystorePath -PathType Leaf)) {
    throw "Release keystore not found: $keystorePath"
}

$storePasswordSecure = Read-Host 'Enter the keystore password' -AsSecureString
$keyPasswordSecure = Read-Host 'Enter the key password (press Enter if it is the same as the keystore password)' -AsSecureString
$aliasInput = Read-Host 'Enter the key alias [filespace]'
$keyAlias = if ([string]::IsNullOrWhiteSpace($aliasInput)) { 'filespace' } else { $aliasInput.Trim() }

function ConvertFrom-SecureInput([System.Security.SecureString]$secureValue) {
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureValue)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
    }
}

function Escape-PropertiesValue([string]$value) {
    $escaped = $value.Replace('\', '\\')
    foreach ($character in @('=', ':', '#', '!')) {
        $escaped = $escaped.Replace($character, "\$character")
    }
    return $escaped
}

$storePassword = ConvertFrom-SecureInput $storePasswordSecure
$keyPassword = if ($keyPasswordSecure.Length -eq 0) { $storePassword } else { ConvertFrom-SecureInput $keyPasswordSecure }

if ([string]::IsNullOrWhiteSpace($storePassword) -or [string]::IsNullOrWhiteSpace($keyPassword)) {
    throw 'Keystore and key passwords must not be empty.'
}

$properties = @(
    'storeFile=app/signing/filespace-own-release.jks'
    "storePassword=$(Escape-PropertiesValue $storePassword)"
    "keyAlias=$(Escape-PropertiesValue $keyAlias)"
    "keyPassword=$(Escape-PropertiesValue $keyPassword)"
)
Set-Content -LiteralPath $propertiesPath -Value $properties -Encoding Ascii

$storePassword = $null
$keyPassword = $null
$storePasswordSecure.Dispose()
$keyPasswordSecure.Dispose()

Write-Host 'Local release signing configured. android/key.properties is ignored by Git.'
