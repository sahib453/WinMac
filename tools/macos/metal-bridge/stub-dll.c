/* The PE side of the Metal bridge: nothing but a module for Wine to bind
   winmac_metal.so to. WinMac finds the library's calls through ntdll. */
#include <windows.h>
BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved)
{
    (void)instance; (void)reason; (void)reserved;
    return TRUE;
}
