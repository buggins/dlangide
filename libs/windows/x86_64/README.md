# mago-mi debugger for Windows (x64)

DlangIDE uses `mago-mi.exe` on Windows to debug D programs: it speaks the GDB/MI protocol that DlangIDE's debugger client uses. These files are copied next to `dlangide.exe` when building on Windows (`copyFiles-windows` in `dub.json`).

| File | What | Source | License |
| --- | --- | --- | --- |
| `mago-mi.exe` | mago debugger with the GDB/MI front end, 64-bit | [rainers/mago](https://github.com/rainers/mago) master 11ccc70 + five pull requests, not merged yet, combined in branch [`mago-mi-dlangide`](https://github.com/buggins/mago/tree/mago-mi-dlangide) of buggins/mago (bca8012): variable objects with children and commands for watch expressions ([rainers/mago#42](https://github.com/rainers/mago/pull/42)), running state and `^running` before the program runs ([rainers/mago#43](https://github.com/rainers/mago/pull/43)), `-data-disassemble` and memory commands ([rainers/mago#44](https://github.com/rainers/mago/pull/44)), no crash at exit ([rainers/mago#45](https://github.com/rainers/mago/pull/45)), the program in a pseudo console for DlangIDE's Output panel ([rainers/mago#46](https://github.com/rainers/mago/pull/46)) | Apache 2.0, `mago-LICENSE.txt`, `mago-NOTICE.txt` |
| `MagoRemote.exe` | 64-bit agent: debugs the 64-bit programs | same build | same |
| `udis86.dll` | x86/x64 disassembler used by mago | same build | BSD, `udis86-LICENSE.txt` |
| `msdia140.dll` | Microsoft Debug Interface Access (DIA) 14.51.36256.0, x64: reads PDB debug info | Visual Studio 2026, `DIA SDK\bin\amd64` | Microsoft distributable code ([Visual Studio 2026 redistribution list](https://learn.microsoft.com/en-us/visualstudio/releases/2026/redistribution)) |

mago loads `msdia140.dll` from its own folder, so no COM registration is needed.

`MagoRemote.exe` is mago's 64-bit agent: mago debugs only 32-bit programs in its own process, 64-bit programs run under the agent. mago-mi looks for the agent first in mago's registry key, which a Visual D installation sets, then next to `mago-mi.exe`: with Visual D installed, its agent is used. An agent without the pseudo console call (rainers/mago#46, e.g. Visual D's) runs the program in a console window instead of DlangIDE's Output panel.

## Supported programs

- 64-bit programs built with `-g` by DMD (x64) or LDC (x64), under the `MagoRemote.exe` agent: breakpoints, stepping, call stack, threads, locals and parameters with D-formatted values; structs, classes and arrays expand in the Variables panel (GDB/MI variable objects with children, #639).
- 32-bit programs (DMD `-m32`) are not supported by the 64-bit mago-mi: it stops on unhandled WOW64 breakpoint exceptions. The 32-bit DlangIDE build bundles the 32-bit mago-mi with the 64-bit `MagoRemote.exe` agent ([`../x86`](../x86/README.md)), which handles both.

## Building

Built by the GitHub Actions workflow of buggins/mago (`build-and-test.yml`, Visual Studio 2022, toolset v143, the Visual Studio SDK) for commit bca8012: [run 47697343900](https://github.com/buggins/mago/actions/runs/47697343900), artifact `mago-bin`. The workflow builds with:

```
msbuild "/p:Configuration=Release StaticDE;Platform=Win32;PlatformToolset=v143" /target:MagoMI\mago-mi MagoDbg_2010.sln
msbuild "/p:Configuration=Release StaticDE;Platform=x64;PlatformToolset=v143" /target:MagoMI\mago-mi MagoDbg_2010.sln
msbuild "/p:Configuration=Release;Platform=x64;PlatformToolset=v143" /target:DebugEngine\MagoRemote MagoDbg_2010.sln
```

The outputs are in `bin\Win32\Release` and `bin\x64\Release`. mago-mi writes `mago-mi-debug.log` next to itself.
