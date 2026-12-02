# DreamWeaver

A five-stage Roblox world (working title). The place file is `Untitled Experience.rbxl`; `scripts/ChibiAvatars.server.luau` goes in ServerScriptService.

## Story Editor

`plugins/StoryEditor.plugin.luau` is a Roblox Studio plugin for writing the stage stories in `ReplicatedStorage.StoryData` without touching Luau. To install it, run:

```
powershell -ExecutionPolicy Bypass -File plugins\install.ps1
```

Then restart Studio and open **Plugins > DreamWeaver > Story Editor**. Pick a stage at the top, a section on the left, edit the speaker, text and picture, and press **Save**. The preview shows each section the way players will see it, and **Play section** runs it with the typewriter effect.
