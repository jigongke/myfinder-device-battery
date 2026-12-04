param([string]$OutputDirectory)
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
foreach($hostName in @('powershell.exe','pwsh.exe')){
    if(Get-Command $hostName -ErrorAction SilentlyContinue){
        & $hostName -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Test-PublishDevicePack.ps1')
        if($LASTEXITCODE -ne 0){throw ('Device pack publication tests failed on '+$hostName)}
    }
}
if(-not $OutputDirectory){$OutputDirectory=Join-Path $root 'tmp\tests'}
$OutputDirectory=[IO.Path]::GetFullPath($OutputDirectory)
New-Item -ItemType Directory -Path $OutputDirectory -Force|Out-Null
$compiler=Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
. (Join-Path $root 'scripts\Manifest.Common.ps1')
$testRelease=Read-DeviceBatteryRelease $root
$testMetadata=Join-Path $OutputDirectory 'AssemblyInfo.tests.cs'
[IO.File]::WriteAllText($testMetadata,('[assembly:System.Reflection.AssemblyInformationalVersion("'+$testRelease.version+'")]'),(New-Object Text.UTF8Encoding($false)))
$appSources=@(Get-ChildItem -LiteralPath (Join-Path $root 'scripts') -Filter '*.cs' -File | Where-Object {$_.Name -notin @('Probe.cs','Tests.cs','AssemblyInfo.cs')} | Sort-Object Name | ForEach-Object {$_.FullName})
$appSources+=$testMetadata
$appSources+=@('/reference:System.IO.Compression.dll','/reference:System.IO.Compression.FileSystem.dll')
$appSources+=('/resource:'+(Join-Path $root 'engine\device_pack_schema.json')+',DevicePackSchema')
$testNames=@('DevicePackTests','UpdateTests','AudioSettingsTests','AudioMenuTests','UiAndControllerTests',
    'AudioStateRegressionTests','PopupStateRegressionTests','GenericDpiTests','WirelessDpiUiTests','MouseActivityTests',
    'ActivityRefreshTests','NativeIdentityTests','UnadaptedDiagnosticTests','CardsFeedbackTests','FeedbackFormTests',
    'UiFeedbackTests','UiMenusTests','ThemeTests','ThemedDialogTests','TrayGroupsTests','WindowsVersionTests','UpdateAnchorTests',
    'UpdateBadgeTests','TrayInteractionTests','WirelessTests','RuntimeTests')
$defines=@{DevicePackTests='DEVICE_PACK_TESTS';UpdateTests='UPDATE_TESTS'}
$noArguments=@('AudioMenuTests','TrayInteractionTests')
$compilerOptions=@('/nologo','/target:exe','/platform:x64','/optimize+','/reference:System.Runtime.Serialization.dll',
    '/reference:System.Windows.Forms.dll','/reference:System.Drawing.dll','/reference:Accessibility.dll')
$pool=[runspacefactory]::CreateRunspacePool(1,[Math]::Min(4,[Environment]::ProcessorCount))
$builds=@()
try {
    $pool.Open()
    foreach($name in $testNames){
        $binary=Join-Path $OutputDirectory ($name+'.exe')
        $options=$compilerOptions+@("/main:$name","/out:$binary")+$appSources+@(Join-Path $PSScriptRoot ($name+'.cs'))
        if($defines.ContainsKey($name)){$options+=('/define:'+$defines[$name])}
        $builder=[powershell]::Create()
        $builder.RunspacePool=$pool
        $null=$builder.AddScript({
            param($compiler,[string[]]$options)
            & $compiler @options
            if($LASTEXITCODE -ne 0){throw ('Compiler exited with code '+$LASTEXITCODE)}
        }).AddArgument($compiler).AddArgument($options)
        $build=[pscustomobject]@{Name=$name;Binary=$binary;Builder=$builder;Pending=$null}
        $builds+=$build
        $build.Pending=$builder.BeginInvoke()
    }
    foreach($build in $builds){
        try{$build.Builder.EndInvoke($build.Pending) | Write-Output}
        catch{throw ($build.Name+' build failed. '+$_.Exception.Message)}
        if($build.Builder.HadErrors){throw ($build.Name+' build failed. '+($build.Builder.Streams.Error -join [Environment]::NewLine))}
        $testArguments=@()
        if($build.Name -notin $noArguments){$testArguments+=$OutputDirectory}
        if($defines.ContainsKey($build.Name)){$testArguments+=$root}
        & $build.Binary @testArguments
        if($LASTEXITCODE -ne 0){throw ($build.Name+' failed.')}
    }
} finally {
    foreach($build in $builds){$build.Builder.Dispose()}
    $pool.Dispose()
}
$installer=Join-Path $PSScriptRoot 'InstallerTests.ps1'
foreach($hostName in @('powershell.exe','pwsh.exe')){
    if(Get-Command $hostName -ErrorAction SilentlyContinue){
        & $hostName -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'UpdateInstallerTests.ps1') -OutputDirectory $OutputDirectory
        if($LASTEXITCODE -ne 0){throw ('Update installer tests failed on '+$hostName)}
    }
}
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installer -OutputDirectory $OutputDirectory
if($LASTEXITCODE -ne 0){throw 'Windows PowerShell installer tests failed.'}
if(Get-Command pwsh.exe -ErrorAction SilentlyContinue){
    & pwsh.exe -NoProfile -File $installer -OutputDirectory $OutputDirectory
    if($LASTEXITCODE -ne 0){throw 'PowerShell 7 installer tests failed.'}
}
$samplerTests=Join-Path $PSScriptRoot 'RuntimeSamplerTests.ps1'
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $samplerTests -OutputDirectory (Join-Path $OutputDirectory 'runtime-sampler')
if($LASTEXITCODE -ne 0){throw 'Windows PowerShell runtime sampler tests failed.'}
if(Get-Command pwsh.exe -ErrorAction SilentlyContinue){
    & pwsh.exe -NoProfile -File $samplerTests -OutputDirectory (Join-Path $OutputDirectory 'runtime-sampler')
    if($LASTEXITCODE -ne 0){throw 'PowerShell 7 runtime sampler tests failed.'}
}
