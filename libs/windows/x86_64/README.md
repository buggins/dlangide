# mago-mi debugger for Windows (x64)

DlangIDE uses `mago-mi.exe` on Windows to debug D programs: it speaks the GDB/MI protocol that DlangIDE's debugger client uses. These files are copied next to `dlangide.exe` when building on Windows (`copyFiles-windows` in `dub.json`).

| File | What | Source | License |
| --- | --- | --- | --- |
| `mago-mi.exe` | mago debugger with the GDB/MI front end, 64-bit | [rainers/mago](https://github.com/rainers/mago) master 480666d, built from branch [`mago-mi-dlangide`](https://github.com/buggins/mago/tree/mago-mi-dlangide) of buggins/mago (23371f8: master with two changes that are not merged there yet, `-exec-arguments` ([rainers/mago#64](https://github.com/rainers/mago/pull/64)) and non-ASCII paths and arguments ([rainers/mago#65](https://github.com/rainers/mago/pull/65))). Master has the mago-mi changes for DlangIDE: variable objects with children and commands for watch expressions ([rainers/mago#42](https://github.com/rainers/mago/pull/42)), running state and `^running` before the program runs ([rainers/mago#43](https://github.com/rainers/mago/pull/43)), `-data-disassemble` and memory commands ([rainers/mago#44](https://github.com/rainers/mago/pull/44)), no crash at exit ([rainers/mago#45](https://github.com/rainers/mago/pull/45)), the program in a pseudo console for DlangIDE's Output panel ([rainers/mago#46](https://github.com/rainers/mago/pull/46)), the agent next to mago-mi preferred over Visual D's ([rainers/mago#47](https://github.com/rainers/mago/pull/47)), register commands ([rainers/mago#49](https://github.com/rainers/mago/pull/49)), no crash after deleting a breakpoint at its own stop ([rainers/mago#50](https://github.com/rainers/mago/pull/50)), one result for `-break-insert` and `-f` breakpoints that bind in DLLs loaded later ([rainers/mago#54](https://github.com/rainers/mago/pull/54)), breakpoints in a DLL loaded again ([rainers/mago#55](https://github.com/rainers/mago/pull/55)), a lock for the breakpoint list ([rainers/mago#56](https://github.com/rainers/mago/pull/56)), function pointer values and no expander for function and `void` pointers ([rainers/mago#59](https://github.com/rainers/mago/pull/59)), pointee children named as in GDB (`*ip`) and none for null pointers ([rainers/mago#61](https://github.com/rainers/mago/pull/61)) | Apache 2.0, `mago-LICENSE.txt`, `mago-NOTICE.txt` |
| `MagoRemote.exe` | 64-bit agent: debugs the 64-bit programs | same build | same |
| `udis86.dll` | x86/x64 disassembler used by mago | same build | BSD, `udis86-LICENSE.txt` |
| `msdia140.dll` | Microsoft Debug Interface Access (DIA) 14.51.36256.0, x64: reads PDB debug info | Visual Studio 2026, `DIA SDK\bin\amd64` | Microsoft distributable code ([Visual Studio 2026 redistribution list](https://learn.microsoft.com/en-us/visualstudio/releases/2026/redistribution)) |

mago loads `msdia140.dll` from its own folder, so no COM registration is needed.

`MagoRemote.exe` is mago's 64-bit agent: mago debugs only 32-bit programs in its own process (which fails in this 64-bit build, see below), 64-bit programs run under the agent. mago-mi uses the 64-bit `MagoRemote.exe` next to itself (rainers/mago#47), so the bundled agent is used also when Visual D is installed; only without it, mago-mi falls back to the agent in mago's registry key, which Visual D sets. An agent without the pseudo console call (rainers/mago#46, e.g. an older Visual D's) runs the program in a console window instead of DlangIDE's Output panel.

## Supported programs

- 64-bit programs built with `-g` by DMD (x64) or LDC (x64), under the `MagoRemote.exe` agent: breakpoints, stepping, call stack, threads, registers (#735), locals and parameters with D-formatted values; structs, classes and arrays expand in the Variables panel (GDB/MI variable objects with children, #639).
- 32-bit programs (DMD `-m32`) are not supported by the 64-bit mago-mi: it stops on unhandled WOW64 breakpoint exceptions. The 32-bit DlangIDE build bundles the 32-bit mago-mi with the 64-bit `MagoRemote.exe` agent ([`../x86`](../x86/README.md)), which handles both.

## Building

Built by the GitHub Actions workflow of buggins/mago (`build-and-test.yml`, Visual Studio 2022, toolset v143, the Visual Studio SDK) for commit 23371f8: [run 52776584961](https://github.com/buggins/mago/actions/runs/52776584961), artifact `mago-bin`. The workflow builds with:

```
msbuild "/p:Configuration=Release StaticDE;Platform=Win32;PlatformToolset=v143" /target:MagoMI\mago-mi MagoDbg_2010.sln
msbuild "/p:Configuration=Release StaticDE;Platform=x64;PlatformToolset=v143" /target:MagoMI\mago-mi MagoDbg_2010.sln
msbuild "/p:Configuration=Release;Platform=x64;PlatformToolset=v143" /target:DebugEngine\MagoRemote MagoDbg_2010.sln
```

The outputs are in `bin\Win32\Release` and `bin\x64\Release`. mago-mi writes `mago-mi-debug.log` next to itself.
