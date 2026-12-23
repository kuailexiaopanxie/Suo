param(
    [string]$SourceImage = "",
    [string]$OutputIco = ""
)

$ErrorActionPreference = "Stop"
$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot "..\..")
if ([string]::IsNullOrWhiteSpace($SourceImage)) {
    $SourceImage = Join-Path $RepoRoot "Resources\MacIconSource.jpg"
}
if ([string]::IsNullOrWhiteSpace($OutputIco)) {
    $OutputIco = Join-Path $RepoRoot "Windows\src\SesameApp\Assets\AppIcon.ico"
}

if (-not (Test-Path $SourceImage)) {
    Write-Warning "Source artwork not found at $SourceImage; skipping icon regeneration."
    exit 0
}

Add-Type -AssemblyName System.Drawing
$outDir = Split-Path $OutputIco -Parent
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

$sizes = @(16, 24, 32, 48, 64, 128, 256)
$srcBmp = [System.Drawing.Image]::FromFile($SourceImage)
$pngBuffers = @()

try {
    foreach ($sz in $sizes) {
        $bmp = New-Object System.Drawing.Bitmap($sz, $sz, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        try {
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            try {
                $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
                $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
                $g.Clear([System.Drawing.Color]::White)
                $g.DrawImage($srcBmp, 0, 0, $sz, $sz)
            } finally { $g.Dispose() }
            $ms = New-Object System.IO.MemoryStream
            $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
            $pngBuffers += ,([PSCustomObject]@{ Size = $sz; Bytes = $ms.ToArray() })
            $ms.Dispose()
        } finally { $bmp.Dispose() }
    }
} finally {
    $srcBmp.Dispose()
}

$fs = [System.IO.File]::Create($OutputIco)
$bw = New-Object System.IO.BinaryWriter($fs)
try {
    $bw.Write([UInt16]0)
    $bw.Write([UInt16]1)
    $bw.Write([UInt16]$pngBuffers.Count)

    $offset = 6 + (16 * $pngBuffers.Count)
    foreach ($item in $pngBuffers) {
        $dim = if ($item.Size -ge 256) { [byte]0 } else { [byte]$item.Size }
        $bw.Write($dim)
        $bw.Write($dim)
        $bw.Write([byte]0)
        $bw.Write([byte]0)
        $bw.Write([UInt16]1)
        $bw.Write([UInt16]32)
        $bw.Write([UInt32]$item.Bytes.Length)
        $bw.Write([UInt32]$offset)
        $offset += $item.Bytes.Length
    }
    foreach ($item in $pngBuffers) {
        $bw.Write($item.Bytes)
    }
} finally {
    $bw.Dispose()
    $fs.Dispose()
}

Write-Host "Generated Windows icon: $OutputIco"
