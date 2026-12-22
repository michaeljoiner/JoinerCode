import Foundation

/// The PowerShell host script for Windows build computers (5.1 and 7), and how it is sent.
///
/// sshd on Windows hands the command to the default shell, which may be cmd.exe or PowerShell, so nothing
/// but a fixed, quote-free line travels as the command: `powershell -EncodedCommand <stub>`. The stub reads
/// two lines from stdin, the host script (base64) and the arguments (base64 words joined by commas), then
/// runs the script with `$JArgs` set. Whatever stdin carries after those two lines belongs to the script:
/// a tar stream, a manifest, or nothing (and its end tells the script the caller is gone).
///
/// Everything the script prints goes through raw stdout and stderr streams, so tar archives and UTF-8
/// logs arrive byte for byte. Roles match the POSIX scripts (`RemoteScripts`): lock, prepare, extract,
/// finishSync, run, pull, probe, clean. Written down in docs/compute-hosts.md.
public enum WindowsScripts {
    /// Reads the script and the arguments from stdin and runs the script. Constant text.
    static let stub = #"""
    $ProgressPreference='SilentlyContinue'
    $ErrorActionPreference='Stop'
    Add-Type -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n);' -Name K -Namespace JC
    $global:JIn=New-Object IO.FileStream((New-Object Microsoft.Win32.SafeHandles.SafeFileHandle([JC.K]::GetStdHandle(-10),$false)),[IO.FileAccess]::Read,1,$false)
    function global:JLine{$m=New-Object IO.MemoryStream;while(($c=$global:JIn.ReadByte()) -ge 0 -and $c -ne 10){if($c -ne 13){$m.WriteByte($c)}};[Text.Encoding]::UTF8.GetString($m.ToArray())}
    $s=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String((JLine)))
    $global:JArgs=[string[]]@((JLine).Split(',')|ForEach-Object{[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_))})
    & ([scriptblock]::Create($s))
    """#

    /// The ssh command line: constant for every call.
    public static let commandLine: String = {
        let encoded = Data(stub.data(using: .utf16LittleEndian) ?? Data()).base64EncodedString()
        return "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand " + encoded
    }()

    /// What goes on stdin before the script's own input.
    public static func prefix(role: String, args: [String]) -> Data {
        let words = ([role] + args).map { Data($0.utf8).base64EncodedString() }.joined(separator: ",")
        return Data((Data(script.utf8).base64EncodedString() + "\n" + words + "\n").utf8)
    }

    public static let lockedMarker = RemoteScripts.lockedMarker

    /// The host script. ASCII only. `$JArgs[0]` is the role.
    public static let script = #"""
    $ErrorActionPreference='Stop'
    $ProgressPreference='SilentlyContinue'
    $role=$JArgs[0]
    $stdout=[Console]::OpenStandardOutput()
    $stderr=[Console]::OpenStandardError()
    function W($s,[string]$t){ $b=[Text.Encoding]::UTF8.GetBytes($t+"`n"); $s.Write($b,0,$b.Length); $s.Flush() }
    function Say([string]$t){ W $stdout $t }
    function Warn([string]$t){ W $stderr $t }
    function Finish([int]$c){ W $stdout ([string][char]1+'JC-EXIT:'+$c+[string][char]1); exit $c }
    # Plain .NET checks: Join-Path throws when a variable names a drive that isn't there, which failed the whole probe.
    function Has([string]$dir,[string]$leaf){
      if(-not $dir){ return $false }
      try{ $p=[IO.Path]::Combine($dir,$leaf); return ([IO.Directory]::Exists($p) -or [IO.File]::Exists($p)) }catch{ return $false }
    }
    function Expand-Root([string]$r){
      if($r.StartsWith('~/') -or $r.StartsWith('~\')){ $r=Join-Path $env:USERPROFILE $r.Substring(2) }
      return ($r -replace '/','\').TrimEnd('\')
    }
    function Read-Text([string]$f){ try{ return (Get-Content -LiteralPath $f -Raw -ErrorAction Stop).Trim() }catch{ return '' } }
    function Quote-Arg([string]$s){
      if($s -ne '' -and $s -notmatch '[\s"]'){ return $s }
      $s=$s -replace '(\\*)"','$1$1\"'
      $s=$s -replace '(\\+)$','$1$1'
      return '"'+$s+'"'
    }
    function Start-Native([string]$exe,[string[]]$a,[string]$cwd,[bool]$stdin){
      $psi=New-Object Diagnostics.ProcessStartInfo
      $psi.FileName=$exe
      $psi.Arguments=(($a|ForEach-Object{Quote-Arg $_}) -join ' ')
      if($cwd){ $psi.WorkingDirectory=$cwd }
      $psi.UseShellExecute=$false
      $psi.RedirectStandardOutput=$true
      $psi.RedirectStandardError=$true
      $psi.RedirectStandardInput=$stdin
      $psi.CreateNoWindow=$true
      return [Diagnostics.Process]::Start($psi)
    }
    function Pump($p){
      $o=$p.StandardOutput.BaseStream.CopyToAsync($stdout)
      $e=$p.StandardError.BaseStream.CopyToAsync($stderr)
      return @($o,$e)
    }
    function Mkdir-Atomic([string]$d){
      $p=Start-Native $env:ComSpec @('/d','/c','mkdir',$d) '' $false
      $null=$p.StandardOutput.ReadToEnd(); $null=$p.StandardError.ReadToEnd()
      $p.WaitForExit()
      return ($p.ExitCode -eq 0)
    }
    function Test-Alive($p){
      if(-not $p){ return $false }
      $x=Get-Process -Id ([int]$p) -ErrorAction SilentlyContinue
      return [bool]($x -and $x.ProcessName -match '^(powershell|pwsh)$')
    }
    function Kill-Tree($p){ try{ & taskkill.exe /PID $p.Id /T /F | Out-Null }catch{} }
    function Under([string]$full,[string]$base){ return ($full -eq $base -or $full.StartsWith($base+'\')) }

    switch($role){

    'lock' {
      $root=Expand-Root $JArgs[1]; $label=$JArgs[2]; $hn=$JArgs[3]
      $lock=Join-Path $root '.joiner-lock'
      New-Item -ItemType Directory -Force -Path $root | Out-Null
      $eofBuf=New-Object byte[] 1
      $eof=$global:JIn.ReadAsync($eofBuf,0,1)
      $said=''
      while($true){
        if($eof.IsCompleted){ exit 129 }
        if(Mkdir-Atomic $lock){
          [IO.File]::WriteAllText("$lock\pid","$PID")
          [IO.File]::WriteAllText("$lock\label",$label)
          [IO.File]::WriteAllText("$lock\since",[string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
          break
        }
        $holder=Read-Text "$lock\pid"
        $stale=$false
        if(-not $holder){
          $age=0; try{ $age=((Get-Date)-(Get-Item -LiteralPath $lock -Force).LastWriteTime).TotalSeconds }catch{}
          if($age -gt 30){ $stale=$true } else { Start-Sleep -Seconds 1; continue }
        } elseif(-not (Test-Alive $holder)){ $stale=$true }
        if($stale){
          if(Mkdir-Atomic "$lock.break"){
            $cur=Read-Text "$lock\pid"
            if($cur -eq $holder -and -not (Test-Alive $cur)){ Remove-Item -LiteralPath $lock -Recurse -Force -ErrorAction SilentlyContinue }
            Remove-Item -LiteralPath "$lock.break" -Recurse -Force -ErrorAction SilentlyContinue
          } else {
            try{ if(((Get-Date)-(Get-Item -LiteralPath "$lock.break" -Force).LastWriteTime).TotalSeconds -gt 60){ Remove-Item -LiteralPath "$lock.break" -Recurse -Force -ErrorAction SilentlyContinue } }catch{}
            Start-Sleep -Seconds 1
          }
          continue
        }
        if($said -ne $holder){
          Warn ('joiner remote: '+$hn+' is busy with "'+(Read-Text "$lock\label")+'" (one job at a time); waiting for it to finish.')
          $said=$holder
        }
        Start-Sleep -Seconds 1
      }
      Say 'JOINER-LOCKED'
      try{ $eof.Wait() }catch{}
      if((Read-Text "$lock\pid") -eq "$PID"){ Remove-Item -LiteralPath $lock -Recurse -Force -ErrorAction SilentlyContinue }
      exit 0
    }

    'prepare' {
      $root=Expand-Root $JArgs[1]
      $mirror=Join-Path $root $JArgs[2]
      New-Item -ItemType Directory -Force -Path (Join-Path $mirror '.joiner-sync') | Out-Null
      Say ([IO.Path]::GetFullPath($mirror))
      $m=Join-Path $mirror '.joiner-sync\manifest.tsv'
      if(Test-Path -LiteralPath $m){
        $f=[IO.File]::OpenRead($m); try{ $f.CopyTo($stdout) } finally { $f.Dispose() }
        $stdout.Flush()
      }
      exit 0
    }

    'extract' {
      $root=Expand-Root $JArgs[1]
      $mirror=[IO.Path]::GetFullPath((Join-Path $root $JArgs[2]))
      if(-not (Test-Path -LiteralPath $mirror -PathType Container)){ Warn 'joiner remote: the mirror folder is missing'; exit 125 }
      $tar=(Get-Command tar.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
      if(-not $tar){ Warn 'joiner remote: tar.exe was not found on this computer'; exit 127 }
      $p=Start-Native $tar @('-xf','-','-C',$mirror) $mirror $true
      $pump=Pump $p
      $global:JIn.CopyTo($p.StandardInput.BaseStream)
      $p.StandardInput.Close()
      $p.WaitForExit()
      [Threading.Tasks.Task]::WaitAll($pump)
      exit $p.ExitCode
    }

    'finishSync' {
      $root=Expand-Root $JArgs[1]
      $mirror=[IO.Path]::GetFullPath((Join-Path $root $JArgs[2]))
      if(-not (Test-Path -LiteralPath $mirror -PathType Container)){ exit 120 }
      for($i=3;$i -lt $JArgs.Count;$i++){
        $rel=$JArgs[$i] -replace '/','\'
        $full=[IO.Path]::GetFullPath((Join-Path $mirror $rel))
        if(-not $full.StartsWith($mirror+'\')){ continue }
        if(Test-Path -LiteralPath $full -PathType Leaf){ Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue }
      }
      $ms=New-Object IO.MemoryStream
      $global:JIn.CopyTo($ms)
      $dir=Join-Path $mirror '.joiner-sync'
      New-Item -ItemType Directory -Force -Path $dir | Out-Null
      $text=[Text.Encoding]::UTF8.GetString($ms.ToArray())
      $paths=($text -split "`n" | Where-Object { $_.Trim() -ne '' } | ForEach-Object { ($_.TrimEnd("`r") -split "`t")[0] }) -join "`n"
      $enc=New-Object Text.UTF8Encoding($false)
      [IO.File]::WriteAllText("$dir\manifest.tsv.new",$text,$enc)
      [IO.File]::WriteAllText("$dir\manifest",$paths+"`n",$enc)
      Move-Item -LiteralPath "$dir\manifest.tsv.new" -Destination "$dir\manifest.tsv" -Force
      exit 0
    }

    'run' {
      $root=Expand-Root $JArgs[1]
      $dir=Join-Path $root $JArgs[2]
      if($JArgs[3] -ne '.'){ $dir=Join-Path $dir ($JArgs[3] -replace '/','\') }
      $mode=$JArgs[4]
      if(-not (Test-Path -LiteralPath $dir -PathType Container)){ Warn ('joiner remote: no folder '+$dir+' on the build computer'); Finish 125 }
      $cargoBin=Join-Path $env:USERPROFILE '.cargo\bin'
      if((Test-Path -LiteralPath $cargoBin) -and (($env:PATH -split ';') -notcontains $cargoBin)){ $env:PATH=$env:PATH+';'+$cargoBin }
      if($mode -eq 'shell'){
        $line=$JArgs[5]
        # The Unix gradlew script can't start here: call the project's gradlew.bat, or a batch file that runs the
        # wrapper jar when there is none. joiner-gradlew only returns the path; a function that ran the build
        # would hide its exit code, and a failed build would read as a success.
        $line=$line -replace '(?<!&)&\s*(\./|\.\\)?gradlew(?=\s|$)','& (joiner-gradlew)'
        $line=$line -replace '(^|[;|(\n]\s*|&&\s*)(\./|\.\\)?gradlew(?=\s|$)','$1& (joiner-gradlew)'
        $host7=(Get-Command pwsh.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        if(-not $host7){ $host7=(Get-Command powershell.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
        $prelude='$ProgressPreference=''SilentlyContinue''; function joiner-gradlew { if(Test-Path -LiteralPath "gradlew.bat"){ (Resolve-Path -LiteralPath "gradlew.bat").ProviderPath } else { $b=Join-Path $env:TEMP "joiner-gradlew.bat"; [IO.File]::WriteAllText($b,"@java -classpath gradle\wrapper\gradle-wrapper.jar org.gradle.wrapper.GradleWrapperMain %*`r`n"); $b } }; '
        $enc=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($prelude+$line))
        $p=Start-Native $host7 @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-OutputFormat','Text','-EncodedCommand',$enc) $dir $true
      } else {
        $exe=$JArgs[5]
        if($exe -match '^(\./|\.\\)?gradlew$'){
          if(Test-Path -LiteralPath (Join-Path $dir 'gradlew.bat')){ $exe=Join-Path $dir 'gradlew.bat' }
          else { $JArgs=@($JArgs[0..4])+@('java','-classpath',(Join-Path $dir 'gradle\wrapper\gradle-wrapper.jar'),'org.gradle.wrapper.GradleWrapperMain')+@($JArgs | Select-Object -Skip 6); $exe='java' }
        }
        $rest=@(); if($JArgs.Count -gt 6){ $rest=$JArgs[6..($JArgs.Count-1)] }
        $found=Get-Command $exe -ErrorAction SilentlyContinue | Where-Object { $_.CommandType -eq 'Application' } | Select-Object -First 1
        if(-not $found){ Warn ('joiner remote: '+$exe+' was not found on the build computer'); Finish 127 }
        $path=$found.Source
        if($path -match '\.(cmd|bat)$'){
          $p=Start-Native $env:ComSpec (@('/d','/c',$path)+$rest) $dir $true
        } else {
          $p=Start-Native $path $rest $dir $true
        }
      }
      $p.StandardInput.Close()
      $pump=Pump $p
      $eofBuf=New-Object byte[] 1
      $eof=$global:JIn.ReadAsync($eofBuf,0,1)
      $killed=$false
      while(-not $p.WaitForExit(250)){
        if($eof.IsCompleted -and -not $killed){ $killed=$true; Kill-Tree $p }
      }
      $p.WaitForExit()
      try{ [Threading.Tasks.Task]::WaitAll($pump,10000) | Out-Null }catch{}
      Finish $p.ExitCode
    }

    'pull' {
      $root=Expand-Root $JArgs[1]
      $mirror=[IO.Path]::GetFullPath((Join-Path $root $JArgs[2]))
      if(-not (Test-Path -LiteralPath $mirror -PathType Container)){ exit 120 }
      $paths=@(); if($JArgs.Count -gt 3){ $paths=$JArgs[3..($JArgs.Count-1)] }
      $missing=$false
      foreach($p in $paths){
        $full=[IO.Path]::GetFullPath((Join-Path $mirror ($p -replace '/','\')))
        if(-not (Test-Path -LiteralPath $full)){ Warn ('joiner remote: '+$p+' was not found in the mirror on the build computer'); $missing=$true; continue }
        if(-not $full.StartsWith($mirror+'\')){ Warn ('joiner remote: '+$p+' leads outside the mirror'); $missing=$true }
      }
      if($missing){ exit 3 }
      $tar=(Get-Command tar.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
      if(-not $tar){ Warn 'joiner remote: tar.exe was not found on this computer'; exit 127 }
      $t=Start-Native $tar (@('-cf','-')+$paths) $mirror $false
      $pump=Pump $t
      $t.WaitForExit()
      [Threading.Tasks.Task]::WaitAll($pump)
      exit $t.ExitCode
    }

    'prune' {
      # Args: root, bytes that should be free, slug to keep. Deletes only build products (see RemoteScripts.prune).
      $root=Expand-Root $JArgs[1]; $want=[int64]$JArgs[2]; $keep=$JArgs[3]
      $freed=[int64]0
      if([IO.Directory]::Exists($root)){
        $drive=[IO.DriveInfo]::new([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($root)))
        $mirrors=@(Get-ChildItem -LiteralPath $root -Force -Directory | Where-Object { $_.Name -ne $keep -and [IO.File]::Exists([IO.Path]::Combine($_.FullName,'.joiner-sync\manifest.tsv')) } | Sort-Object { [IO.File]::GetLastWriteTimeUtc([IO.Path]::Combine($_.FullName,'.joiner-sync\manifest.tsv')) })
        foreach($m in $mirrors){
          if($drive.AvailableFreeSpace -ge $want){ break }
          $tracked=@([IO.File]::ReadAllLines([IO.Path]::Combine($m.FullName,'.joiner-sync\manifest.tsv')))
          $found=@(Get-ChildItem -LiteralPath $m.FullName -Force -Directory -Recurse -Depth 3 -ErrorAction SilentlyContinue | Where-Object {
            if($_.Attributes -band [IO.FileAttributes]::ReparsePoint){ return $false }
            $up=$_.Parent.FullName
            ($_.Name -eq 'build' -and ((Has $up 'build.gradle') -or (Has $up 'build.gradle.kts'))) -or ($_.Name -eq 'target' -and (Has $up 'Cargo.toml')) -or ($_.Name -eq '.build' -and (Has $up 'Package.swift')) })
          foreach($d in $found){
            if(-not [IO.Directory]::Exists($d.FullName)){ continue }
            $rel=$d.FullName.Substring($m.FullName.Length+1).Replace('\','/')+'/'
            if($tracked | Where-Object { $_.StartsWith($rel,[StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1){ continue }
            $before=$drive.AvailableFreeSpace
            Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
            $freed+=[Math]::Max([int64]0,$drive.AvailableFreeSpace-$before)
          }
        }
      }
      Say ([string]$freed)
      exit 0
    }

    'clean' {
      $root=Expand-Root $JArgs[1]
      $bytes=0
      if(Test-Path -LiteralPath $root){
        Get-ChildItem -LiteralPath $root -Force | Where-Object { $_.Name -ne '.joiner-lock' -and $_.Name -ne '.joiner-lock.break' } | ForEach-Object {
          try{ $bytes+=(Get-ChildItem -LiteralPath $_.FullName -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum }catch{}
          Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
      }
      Say ([string]$bytes)
      exit 0
    }

    'probe' {
      $root=Expand-Root $JArgs[1]
      $withMirror=($JArgs.Count -gt 2 -and $JArgs[2] -eq '1')
      $lock=Join-Path $root '.joiner-lock'
      Say '@@home'; Say $env:USERPROFILE
      Say '@@lock'
      if(Test-Path -LiteralPath $lock){
        $pid2=Read-Text "$lock\pid"
        if(Test-Alive $pid2){
          Say ('pid='+$pid2); Say ('since='+(Read-Text "$lock\since")); Say ('label='+(Read-Text "$lock\label"))
        }
      }
      $os=$null; try{ $os=Get-CimInstance Win32_OperatingSystem }catch{}
      Say '@@os'
      Say 'windows'
      if($os){ Say $os.Version; Say $os.Caption } else { Say ([Environment]::OSVersion.Version.ToString()) }
      Say '@@cpu'
      Say ('count='+$env:NUMBER_OF_PROCESSORS)
      try{
        $l=(Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
        if($l -ne $null){ Say ('loadpct='+[int]$l) }
      }catch{}
      Say '@@mem'
      if($os){ Say ('MemTotal: '+$os.TotalVisibleMemorySize+' kB'); Say ('MemAvailable: '+$os.FreePhysicalMemory+' kB') }
      Say '@@df'
      try{
        $drive=[IO.Path]::GetPathRoot([IO.Path]::GetFullPath($root))
        if(-not $drive){ $drive=[IO.Path]::GetPathRoot($env:USERPROFILE) }
        Say ('free_bytes='+([IO.DriveInfo]::new($drive)).AvailableFreeSpace)
      }catch{}
      Say '@@batt'
      try{
        $b=Get-CimInstance Win32_Battery | Select-Object -First 1
        if($b){ Say ('ac='+$(if($b.BatteryStatus -eq 1){0}else{1})); Say ('pct='+$b.EstimatedChargeRemaining) }
      }catch{}
      Say '@@shell'
      if(Get-Command pwsh.exe -ErrorAction SilentlyContinue){ Say 'pwsh' } else { Say 'powershell' }
      Say '@@tools'
      function Tool([string]$name,[string]$exe,[string[]]$a,[bool]$probeVersion){
        $c=Get-Command $exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if(-not $c){ return }
        if(-not $probeVersion){ Say ($name+'=found'); return }
        $v=''
        try{ $v=(& $c.Source @a 2>&1 | Select-Object -First 1) }catch{}
        Say ($name+'='+$v)
      }
      $cargoBin=Join-Path $env:USERPROFILE '.cargo\bin'
      if((Test-Path -LiteralPath $cargoBin) -and (($env:PATH -split ';') -notcontains $cargoBin)){ $env:PATH=$env:PATH+';'+$cargoBin }
      Tool 'cargo' 'cargo.exe' @('--version') $true
      Tool 'dotnet' 'dotnet.exe' @('--version') $true
      Tool 'node' 'node.exe' @('--version') $true
      Tool 'go' 'go.exe' @('version') $true
      Tool 'docker' 'docker.exe' @('--version') $true
      Tool 'gradle' 'gradle.bat' @() $false
      # Gradle builds need a JDK and the Android SDK (with a platform installed). Only the SDK the variables
      # name counts: local.properties isn't copied, so that's the one Gradle finds there.
      if((Get-Command java.exe -CommandType Application -ErrorAction SilentlyContinue) -or (Has $env:JAVA_HOME 'bin\java.exe')){ Say 'java=found' }
      foreach($d in @($env:ANDROID_HOME,$env:ANDROID_SDK_ROOT)){
        if(Has $d 'platforms'){ Say 'android=found'; break }
      }
      $vsw=Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
      if(Test-Path -LiteralPath $vsw){
        $v=''; try{ $v=(& $vsw -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationVersion 2>$null | Select-Object -First 1) }catch{}
        if($v){ Say ('msvc='+$v) }
      }
      if($withMirror){
        Say '@@mirror'
        $n=0
        if(Test-Path -LiteralPath $root){
          try{ $n=(Get-ChildItem -LiteralPath $root -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum }catch{}
        }
        Say ([string]([int64]$n))
      }
      Say '@@end'
      exit 0
    }

    default { Warn ('joiner remote: unknown role '+$role); exit 2 }
    }
    """#
}
