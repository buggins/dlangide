# mago-mi debugger for Windows (x86)

The 32-bit counterpart of [`../x86_64`](../x86_64/README.md), copied next to `dlangide.exe` when DlangIDE is built for x86 (`copyFiles-windows-x86` in `dub.json`).

| File | What | Source | License |
| --- | --- | --- | --- |
| `mago-mi.exe` | mago debugger with the GDB/MI front end, 32-bit | [rainers/mago](https://github.com/rainers/mago) master 11ccc70 + six pull requests, not merged yet, combined in branch [`mago-mi-dlangide`](https://github.com/buggins/mago/tree/mago-mi-dlangide) of buggins/mago (76c7027): variable objects with children and commands for watch expressions ([rainers/mago#42](https://github.com/rainers/mago/pull/42)), running state and `^running` before the program runs ([rainers/mago#43](https://github.com/rainers/mago/pull/43)), `-data-disassemble` and memory commands ([rainers/mago#44](https://github.com/rainers/mago/pull/44)), no crash at exit ([rainers/mago#45](https://github.com/rainers/mago/pull/45)), the program in a pseudo console for DlangIDE's Output panel ([rainers/mago#46](https://github.com/rainers/mago/pull/46)), the agent next to mago-mi preferred over Visual D's ([rainers/mago#47](https://github.com/rainers/mago/pull/47)) | Apache 2.0, `mago-LICENSE.txt`, `mago-NOTICE.txt`; udis86 (linked in): BSD, `udis86-LICENSE.txt` |
| `MagoRemote.exe` | 64-bit agent: the 32-bit mago-mi debugs 64-bit programs through it | same build, x64 | same |
| `msdia140.dll` | Microsoft Debug Interface Access (DIA) 14.51.36256.0, x86: reads PDB debug info | Visual Studio 2026, `DIA SDK\bin` | Microsoft distributable code ([Visual Studio 2026 redistribution list](https://learn.microsoft.com/en-us/visualstudio/releases/2026/redistribution)) |

mago-mi loads `msdia140.dll` from its own folder, so no COM registration is needed.

`MagoRemote.exe` is mago's 64-bit agent: mago debugs only 32-bit programs in its own process, 64-bit programs run under the agent. mago-mi uses the 64-bit `MagoRemote.exe` next to itself (rainers/mago#47), so the bundled agent is used also when Visual D is installed; only without it, mago-mi falls back to the agent in mago's registry key, which Visual D sets. An agent without the pseudo console call (rainers/mago#46, e.g. an older Visual D's) runs the program in a console window instead of DlangIDE's Output panel.

## Supported programs

32-bit (DMD `-m32`) and 64-bit programs built with `-g` by DMD or LDC: breakpoints, stepping, call stack, threads, locals and parameters with D-formatted values; structs, classes and arrays expand in the Variables panel (#639). 64-bit programs run under the `MagoRemote.exe` agent.

## Building

Built by the GitHub Actions workflow of buggins/mago (`build-and-test.yml`, Visual Studio 2022, toolset v143, the Visual Studio SDK) for commit 76c7027: [run 47713545918](https://github.com/buggins/mago/actions/runs/47713545918), artifact `mago-bin`. The workflow builds with:

```
msbuild "/p:Configuration=Release StaticDE;Platform=Win32;PlatformToolset=v143" /target:MagoMI\mago-mi MagoDbg_2010.sln
msbuild "/p:Configuration=Release StaticDE;Platform=x64;PlatformToolset=v143" /target:MagoMI\mago-mi MagoDbg_2010.sln
msbuild "/p:Configuration=Release;Platform=x64;PlatformToolset=v143" /target:DebugEngine\MagoRemote MagoDbg_2010.sln
```

The outputs are in `bin\Win32\Release` and `bin\x64\Release`. mago-mi writes `mago-mi-debug.log` next to itself.
