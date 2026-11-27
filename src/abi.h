#pragma once

// Minimal Win64 imports. The driver is built without a CRT or Windows SDK.
using U32 = unsigned long;
using U64 = unsigned long long;
using Handle = void*;
using Bool = int;
static_assert(sizeof(U32) == 4 && sizeof(void*) == 8);

#define WIN extern "C" __declspec(dllimport)
WIN Bool VirtualProtect(void*, U64, U32, U32*);
WIN Bool GetModuleHandleExW(U32, const wchar_t*, Handle*);
WIN U32 GetModuleFileNameW(Handle, wchar_t*, U32);
WIN U64 GetTickCount64();
WIN U32 TlsAlloc();
WIN void* TlsGetValue(U32);
WIN Bool TlsSetValue(U32, void*);
WIN void AcquireSRWLockExclusive(void**);
WIN void ReleaseSRWLockExclusive(void**);
WIN Handle CreateFileW(const wchar_t*, U32, U32, void*, U32, U32, Handle);
WIN Bool ReadFile(Handle, void*, U32, U32*, void*);
WIN Bool CloseHandle(Handle);
WIN Handle CreateFileMappingW(Handle, void*, U32, U32, U32, const wchar_t*);
WIN void* MapViewOfFile(Handle, U32, U32, U32, U64);
WIN double pow(double, double);
extern "C" double sqrt(double);
extern "C" void* _InterlockedCompareExchangePointer(void* volatile*, void*, void*);
extern "C" long _InterlockedIncrement(volatile long*);
#pragma intrinsic(sqrt)
#pragma intrinsic(_InterlockedCompareExchangePointer, _InterlockedIncrement)
#undef WIN

// Valve OpenVR Win64 driver ABI subset, derived from openvr_driver.h.
// The accompanying Valve license applies to these declarations.
namespace vr {
using Component = U64;
using Container = U64;
using InitError = int;
using InputError = int;
using PropError = int;
struct PropertyRead {
    int property;
    void* buffer;
    unsigned int capacity;
    unsigned int tag;
    unsigned int required;
    PropError error;
};
static_assert(sizeof(PropertyRead) == 32);
class DriverContext {
public:
    virtual void* GetGenericInterface(const char*, InitError*) = 0;
    virtual U64 GetDriverHandle() = 0;
};
class Provider {
public:
    virtual InitError Init(DriverContext*) = 0;
    virtual void Cleanup() = 0;
    virtual const char* const* GetInterfaceVersions() = 0;
    virtual void RunFrame() = 0;
    virtual bool ShouldBlockStandbyMode() = 0;
    virtual void EnterStandby() = 0;
    virtual void LeaveStandby() = 0;
};
class Properties {
public:
    virtual PropError ReadPropertyBatch(Container, PropertyRead*, unsigned int) = 0;
};
class Log {
public:
    virtual void Write(const char*) = 0;
};
inline constexpr char ProviderVersion[] = "IServerTrackedDeviceProvider_004";
inline constexpr int InitFailed = 200;
inline constexpr int InterfaceNotFound = 105;
inline constexpr unsigned CreateScalarSlot = 2;
inline constexpr unsigned UpdateScalarSlot = 3;
inline constexpr int ScalarAbsolute = 0;
inline constexpr int ScalarTwoSided = 1;
inline constexpr int Int32Tag = 2;
inline constexpr int StringTag = 5;
inline constexpr int ControllerClass = 2;
inline constexpr int DeviceClass = 1029;
inline constexpr int InputProfilePath = 1037;
inline constexpr int ControllerRoleHint = 3007;
inline constexpr int ControllerType = 7000;
}
