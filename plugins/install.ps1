# Installs the Story Editor into Roblox Studio as a local plugin.
#
#   powershell -ExecutionPolicy Bypass -File plugins\install.ps1
#
# It wraps StoryEditor.plugin.luau in a plugin model file and puts it in
# %LOCALAPPDATA%\Roblox\Plugins. Studio picks up changes to that folder by
# itself, so re-run this after editing the plugin. Then look in the Plugins
# tab for DreamWeaver > Story Editor.

param(
	[string]$PluginsFolder = (Join-Path $env:LOCALAPPDATA 'Roblox\Plugins')
)

$ErrorActionPreference = 'Stop'

$sourcePath = Join-Path $PSScriptRoot 'StoryEditor.plugin.luau'
$source = [IO.File]::ReadAllText($sourcePath, [Text.Encoding]::UTF8)

# "]]>" would end the CDATA block early, so split it across two blocks
$cdata = $source.Replace(']]>', ']]]]><![CDATA[>')

$model = @"
<roblox xmlns:xmime="http://www.w3.org/2005/05/xmlmime" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:noNamespaceSchemaLocation="http://www.roblox.com/roblox.xsd" version="4">
	<Item class="Script" referent="RBX0">
		<Properties>
			<string name="Name">DreamWeaverStoryEditor</string>
			<token name="RunContext">0</token>
			<ProtectedString name="Source"><![CDATA[$cdata]]></ProtectedString>
		</Properties>
	</Item>
</roblox>
"@

New-Item -ItemType Directory -Force -Path $PluginsFolder | Out-Null
$target = Join-Path $PluginsFolder 'DreamWeaverStoryEditor.rbxmx'
[IO.File]::WriteAllText($target, $model, (New-Object Text.UTF8Encoding $false))
Write-Host "Installed the Story Editor plugin to $target"
