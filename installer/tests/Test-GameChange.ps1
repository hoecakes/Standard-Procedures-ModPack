# Offline. Requires one signed portable release and its matching Steam game.
# Only the signed release's preparation helper runs. Nothing is installed or launched for play.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$OutputDir,
    [Parameter(Mandatory)][string]$GameDir,
    [string]$WorkDir,
    [ValidatePattern('^[0-9]+\.[0-9]+\.[0-9]+$')][string]$Version
)
$ErrorActionPreference = 'Stop'
$folder = (Get-Item -LiteralPath $OutputDir).FullName
$game = (Get-Item -LiteralPath $GameDir).FullName
if (!$Version) {
    $indexes = @(Get-ChildItem -LiteralPath $folder -File -Filter 'Cash-Run-Map-Pack-*.update')
    if ($indexes.Count -ne 1 -or $indexes[0].Name -cnotmatch '^Cash-Run-Map-Pack-([0-9]+\.[0-9]+\.[0-9]+)\.update$') {
        throw 'Supply -Version or use a folder containing one signed update.'
    }
    $Version = $matches[1]
}
$stem = Join-Path $folder "Cash-Run-Map-Pack-$Version"
$framework = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319'
$scratch = if ($WorkDir) { (Get-Item -LiteralPath $WorkDir).FullName } else { $folder }
$stage = Join-Path $scratch ('GameChange-' + [guid]::NewGuid().ToString('N'))
$runner = Join-Path $stage 'TestGameChange.exe'
$probe = Join-Path $stage 'TestGameChange.cs'
function Remove-GameChangeFixture([string]$ParentDir,[string]$TargetDir) {
    $dir = Get-Item -LiteralPath $TargetDir -Force
    if ($dir.FullName -cne $TargetDir -or $dir.Parent.FullName -cne $ParentDir -or
        ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected test folder.' }
    Remove-Item -LiteralPath $dir.FullName -Recurse -Force
}

$null = New-Item -ItemType Directory -Path $stage
try {
    @'
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Reflection;

internal static class TestGameChange {
    static void Require(bool ok,string reason) {
        if (!ok) throw new InvalidDataException(reason);
    }

    static void Run(string stem,string game,bool good) {
        string home=AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
        string temp=Directory.GetParent(home).FullName;
        var index=UpdateIndex.Parse(File.ReadAllBytes(stem+".update"));
        Require(stem.EndsWith("-"+index.Version),"Wrong release index.");
        if (good) {
            Require(Package.Valid(stem+".zip",index.ArchiveHash),"Unexpected portable ZIP.");
            ZipFile.ExtractToDirectory(stem+".zip",Path.Combine(temp,"cache"));
        }
        string cache=Path.Combine(temp,"cache",Package.Title);
        File.Copy(Path.Combine(cache,"Play Cash Run.cmd"),Path.Combine(home,"Play Cash Run.cmd"));
        if (!good) {
            game=Directory.CreateDirectory(Path.Combine(temp,"incompatible")).FullName;
            File.WriteAllText(Path.Combine(game,Package.GameExe),"incompatible");
        }

        // Only this test process has stale Steam metadata. Never change the signed child.
        var field=typeof(Package).GetField("GameFiles",BindingFlags.Static|BindingFlags.NonPublic);
        ((Dictionary<string,string>)field.GetValue(null))[Package.GameExe]=new string('0',64);
        var error=Console.Error;
        var log=new StringWriter();
        Console.SetError(log);
        int rc=Package.Main(new[]{"--test-root",home,"--reuse",cache,"--game-dir",game,"--prepare-only","--no-shortcut"});
        Console.SetError(error);
        Require(rc==SteamBuildMismatch.ExitCode && log.ToString().Contains(Package.GameExe),
                "Parent did not reject the stale Steam digest: "+log);
        Require(Package.Test && Package.Root==home && PackUpdate.Location==Path.Combine(home,"Updates"),
                "Expected an isolated portable installation.");
        Package.ActiveVersion="0.0.0";
        string dest=Path.Combine(PackUpdate.Location,index.Version);
        string active=Path.Combine(PackUpdate.Location,"Active.update");
        var plan=new PackUpdate {Index=index,Destination=dest};
        plan.Compare(delegate {});
        Require(!plan.Whole && plan.Reused==index.Files.Count && plan.Bytes==0,"Expected full reuse, no network.");
        try {
            plan.Apply(false,delegate {});
        } catch (SteamBuildMismatch ex) {
            if (good || !ex.Message.Contains(Package.GameExe)) throw;
            Require(!Package.Ready && Package.Root==home && Package.ActiveVersion=="0.0.0" &&
                    !Directory.Exists(dest) && !File.Exists(active) && Directory.GetFileSystemEntries(PackUpdate.Location).Length==0,
                    "Rejected preparation left an activation, installation or staging files.");
            Console.WriteLine("PASS incompatible game rejected and rolled back without activation");
            return;
        }
        Require(good && Package.Ready && Package.Root==dest && Package.ActiveVersion==index.Version &&
                File.Exists(Path.Combine(dest,"Game","override.cfg")) && File.ReadAllBytes(active).SequenceEqual(index.Signed),
                "Expected only a prepared, compatible release to be activated.");
        Console.WriteLine("PASS stale parent handed off to signed Play.exe "+index.Version+" with zero download bytes");
    }

    [STAThread]
    static int Main(string[] args) {
        try { Run(args[0],args[1],args[2]=="good"); return 0; }
        catch(Exception ex) { Console.Error.WriteLine(ex); return 1; }
    }
}
'@ | Set-Content -LiteralPath $probe -Encoding UTF8
    $options = @('/nologo','/noconfig','/target:exe','/platform:x64','/codepage:65001',
                 '/main:TestGameChange','/resource:UpdateKey.xml,update-key',"/out:$runner")
    foreach ($lib in 'System','System.Core','System.Web.Extensions','System.Windows.Forms','System.Drawing',
                     'System.IO.Compression','System.IO.Compression.FileSystem','Microsoft.CSharp') {
        $options += '/reference:' + (Join-Path $framework "$lib.dll")
    }
    Push-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)
    try {
        & (Join-Path $framework 'csc.exe') @options Program.cs PackUpdate.cs UpdateFeed.cs Window.cs Theme.cs $probe
        if ($LASTEXITCODE) { throw "Could not compile updater test ($LASTEXITCODE)." }
    } finally { Pop-Location }
    foreach ($case in 'good','bad') {
        $copy = (New-Item -ItemType Directory -Path (Join-Path $stage $case)).FullName
        $play = Join-Path $copy 'Play.exe'
        Copy-Item -LiteralPath $runner -Destination $play
        & $play $stem $game $case
        if ($LASTEXITCODE) { throw "Game change test failed ($case)." }
        Remove-GameChangeFixture $stage $copy
    }
} finally {
    Remove-GameChangeFixture $scratch $stage
}
