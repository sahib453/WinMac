# Loading External Plugins (`WINMAC_MODS_DIR`)

WinMac can load user-supplied `.asi` and `.dll` plugins from a folder outside the
repository before the title's entry point runs. This feature is **off by default**
and does nothing unless `WINMAC_MODS_DIR` is set.

Nothing from the title and no third-party binaries belong inside the WinMac
repository (see [asset-policy.md](asset-policy.md)). Keep your plugins in a
separate directory so WinMac updates never touch them.

## Usage

Put your `.asi` or `.dll` files in a folder outside the repository (for example
`~/winmac-mods`) and set `WINMAC_MODS_DIR` when launching:

```bash
WINMAC_MODS_DIR="$HOME/winmac-mods" tools/macos/repro-native.sh "/path/to/<title executable>.exe"
```

Both a macOS path (`/Users/...`) and a Wine path (`Z:\...`) work; `tools/macos/winmac.sh`
converts a leading `/` path to `Z:\...` automatically.

## Load Order and Logging

1. WinMac maps the title executable, binds its imports, and installs its own hooks.
2. Right before entering the title's main thread, WinMac scans `WINMAC_MODS_DIR`
   (top level only; subdirectories are ignored) for files ending in `.asi` or `.dll`
   (case-insensitive), sorted alphabetically by lowercase filename.
3. Each file is loaded via `LoadLibraryW`, and WinMac prints one line per file:

```text
mods           loaded example.asi
mods           failed to load broken.asi (win32 error 193)
```

A plugin that fails to load logs its Win32 error code and does not stop the
remaining plugins or the title from starting.

## Compatibility Notes

Because WinMac runs the title inside `winmac.exe` under CrossOver Wine with a
native Metal backend, plugin compatibility depends on how a plugin is written:

- **Works best:** standalone x86_64 `.asi` / `.dll` plugins that locate the
  title image by scanning process memory (for example with `VirtualQuery`) and
  patch or hook title code without drawing a D3D12 overlay.
- **Usually does not work on native Metal (`WINMAC_GPU=metal`):** plugins that
  hook PC D3D12 (`IDXGISwapChain::Present`) to render in-game ImGui/trainer
  menus, since the native Metal backend does not present through a PC D3D12
  swap chain.
- **May fail to locate the title:** plugins that assume `GetModuleHandle(NULL)`
  returns the title's base address. In WinMac, `GetModuleHandle(NULL)` returns
  `winmac.exe`, because the title executable is mapped separately by
  `winmac-loader`.
- **Proxy DLLs (`winmm.dll`, `xinput1_4.dll`):** prefer `.asi` or a normal
  plugin name rather than a system proxy filename inside `WINMAC_MODS_DIR`, so
  the plugin does not try to wrap a system DLL unnecessarily.

## Disabling or Removing Plugins

Unset `WINMAC_MODS_DIR` to launch without any plugins, or move individual files
out of the folder. If a plugin writes save-persistent changes, follow that
plugin's own uninstall steps before removing it.
