#include "filter.h"

namespace {
using Create = vr::InputError (*)(void*, vr::Container, const char*, vr::Component*, int, int);
using Update = vr::InputError (*)(void*, vr::Component, float, double);
struct Hook {
    void** table;
    Create create;
    Update update;
};
Hook hooks[2];

struct Stick {
    vr::Container container;
    int source;
    int hand; // 0 pending, 1 left, 2 right, -1 another controller.
    vr::Component axis[2];
    Vector raw;
    Vector output;
};
Stick sticks[64];
struct Sample {
    int seen;
    Vector raw;
    Vector output;
    U32 count;
    U64 tick;
};
struct Status {
    volatile long sequence;
    int version;
    U64 tick;
    Sample hand[2];
    int discovered;
};
static_assert(sizeof(Settings) == 48 && sizeof(Sample) == 32 && sizeof(Status) == 88);
Sample samples[2];
Status* status;
Handle shared;
void* lock;
U32 tls = 0xffffffff;
bool active;
vr::Properties* properties;
Settings settings = DefaultSettings;
wchar_t settingsPath[1024];
U64 lastReload;
U64 lastStatus;

class Guard {
public:
    Guard() { AcquireSRWLockExclusive(&lock); }
    ~Guard() { ReleaseSRWLockExclusive(&lock); }
};

bool Equal(const char* a, const char* b) {
    while (*a && *a == *b) { ++a; ++b; }
    return *a == *b;
}

bool EndsWith(const char* value, const char* suffix) {
    const char* end = value;
    const char* tail = suffix;
    while (*end) ++end;
    while (*tail) ++tail;
    while (tail != suffix) {
        if (end == value || *--end != *--tail) return false;
    }
    return true;
}

void Record(vr::Container container, int source, int axis, vr::Component component) {
    Guard guard;
    if (!active) return;
    for (Stick& stick : sticks) {
        if (stick.container == 0 || (stick.container == container && stick.source == source)) {
            if (stick.container && stick.axis[axis] != component) {
                if (axis == 0) stick.raw.x = stick.output.x = 0;
                else stick.raw.y = stick.output.y = 0;
            }
            stick.container = container;
            stick.source = source;
            stick.axis[axis] = component;
            return;
        }
    }
}

template<unsigned N>
vr::InputError Capture(void* self, vr::Container container, const char* path,
                       vr::Component* handle, int type, int units) {
    if (TlsGetValue(tls)) return hooks[N].create(self, container, path, handle, type, units);
    TlsSetValue(tls, reinterpret_cast<void*>(1));
    auto result = hooks[N].create(self, container, path, handle, type, units);
    TlsSetValue(tls, nullptr);
    if (result == 0 && path && handle && *handle && container &&
        type == vr::ScalarAbsolute && units == vr::ScalarTwoSided) {
        if (Equal(path, "/input/joystick/x")) Record(container, 0, 0, *handle);
        if (Equal(path, "/input/joystick/y")) Record(container, 0, 1, *handle);
        if (Equal(path, "/input/thumbstick/x")) Record(container, 1, 0, *handle);
        if (Equal(path, "/input/thumbstick/y")) Record(container, 1, 1, *handle);
    }
    return result;
}

struct Output {
    float current;
    float other;
    vr::Component otherHandle;
};

Output Remap(vr::Component component, float value) {
    if (!(value >= -1.001f && value <= 1.001f) || !component) return {value, 0, 0};
    Guard guard;
    if (!active) return {value, 0, 0};
    for (Stick& stick : sticks) {
        if (stick.hand < 0 || (stick.axis[0] != component && stick.axis[1] != component)) continue;
        bool x = stick.axis[0] == component;
        if (x) stick.raw.x = value;
        else stick.raw.y = value;
        Vector output = stick.raw;
        if (stick.hand > 0 && settings.enabled && stick.axis[0] && stick.axis[1]) {
            output = Filter(stick.raw, settings.hand[stick.hand - 1]);
        }
        Vector old = stick.output;
        stick.output = output;
        if (stick.hand > 0) {
            Sample& sample = samples[stick.hand - 1];
            sample = {1, stick.raw, output, sample.count + 1, GetTickCount64()};
        }
        if (x) return {output.x, output.y, old.y == output.y ? 0 : stick.axis[1]};
        return {output.y, output.x, old.x == output.x ? 0 : stick.axis[0]};
    }
    return {value, 0, 0};
}

template<unsigned N>
vr::InputError Transform(void* self, vr::Component handle, float value, double offset) {
    Update update = hooks[N].update;
    if (TlsGetValue(tls)) return update(self, handle, value, offset);
    TlsSetValue(tls, reinterpret_cast<void*>(1));
    Output output = Remap(handle, value);
    auto result = update(self, handle, output.current, offset);
    if (result == 0 && output.otherHandle) update(self, output.otherHandle, output.other, offset);
    TlsSetValue(tls, nullptr);
    return result;
}

bool Replace(void** entry, void* old, void* replacement) {
    U32 protection;
    if (!VirtualProtect(entry, sizeof(void*), 0x04, &protection)) return false;
    void* observed = _InterlockedCompareExchangePointer(entry, replacement, old);
    U32 unused;
    VirtualProtect(entry, sizeof(void*), protection, &unused);
    return observed == old;
}

const Create captures[] = {Capture<0>, Capture<1>};
const Update transforms[] = {Transform<0>, Transform<1>};

bool Attach(void* object, unsigned index) {
    if (!object) return false;
    void** table = *static_cast<void***>(object);
    for (const Hook& hook : hooks) if (hook.table == table) return true;
    Hook& hook = hooks[index];
    hook.create = reinterpret_cast<Create>(table[vr::CreateScalarSlot]);
    hook.update = reinterpret_cast<Update>(table[vr::UpdateScalarSlot]);
    if (!hook.create || !hook.update) return false;
    if (!Replace(&table[vr::CreateScalarSlot], reinterpret_cast<void*>(hook.create),
                 reinterpret_cast<void*>(captures[index]))) return false;
    if (!Replace(&table[vr::UpdateScalarSlot], reinterpret_cast<void*>(hook.update),
                 reinterpret_cast<void*>(transforms[index]))) {
        Replace(&table[vr::CreateScalarSlot], reinterpret_cast<void*>(captures[index]),
                reinterpret_cast<void*>(hook.create));
        return false;
    }
    hook.table = table;
    return true;
}

void Detach() {
    for (unsigned i = 0; i < 2; ++i) {
        const Hook& hook = hooks[i];
        if (!hook.table) continue;
        Replace(&hook.table[vr::UpdateScalarSlot], reinterpret_cast<void*>(transforms[i]),
                reinterpret_cast<void*>(hook.update));
        Replace(&hook.table[vr::CreateScalarSlot], reinterpret_cast<void*>(captures[i]),
                reinterpret_cast<void*>(hook.create));
    }
}

int Identify(vr::Container container) {
    int deviceClass = 0;
    int role = 0;
    char type[128];
    char profile[512];
    vr::PropertyRead batch[] = {
        {vr::DeviceClass, &deviceClass, sizeof(deviceClass)},
        {vr::ControllerRoleHint, &role, sizeof(role)},
        {vr::ControllerType, type, sizeof(type)},
        {vr::InputProfilePath, profile, sizeof(profile)}
    };
    for (auto& item : batch) item.error = -1;
    properties->ReadPropertyBatch(container, batch, 4);
    if (batch[0].error != 0 || batch[0].tag != vr::Int32Tag) return 0;
    if (deviceClass != vr::ControllerClass) return -1;
    if (batch[1].error != 0 || batch[1].tag != vr::Int32Tag || (role != 1 && role != 2)) return 0;
    type[sizeof(type) - 1] = 0;
    profile[sizeof(profile) - 1] = 0;
    if (batch[2].error == 0 && batch[2].tag == vr::StringTag && Equal(type, "oculus_touch")) return role;
    if (batch[3].error == 0 && batch[3].tag == vr::StringTag &&
        (EndsWith(profile, "oculus}/input/touch_profile.json") ||
         EndsWith(profile, "/oculus/input/touch_profile.json"))) return role;
    return 0; // Properties can arrive after the component registrations.
}

void RefreshHands() {
    for (Stick& stick : sticks) {
        vr::Container container;
        {
            Guard guard;
            if (!active || stick.hand || !stick.container) continue;
            container = stick.container;
        }
        int hand = Identify(container);
        if (hand) {
            Guard guard;
            if (stick.container == container) stick.hand = hand;
        }
    }
}

bool LocateSettings(Handle module) {
    U32 length = GetModuleFileNameW(module, settingsPath, 1024);
    if (!length || length >= 1000) return false;
    for (int level = 0; level < 4; ++level) {
        while (length && settingsPath[length - 1] != L'\\') --length;
        if (!length) return false;
        --length;
    }
    const wchar_t name[] = L"\\settings.dat";
    for (unsigned i = 0; i < sizeof(name) / sizeof(name[0]); ++i) settingsPath[length + i] = name[i];
    return true;
}

void LoadSettings() {
    auto invalid = reinterpret_cast<Handle>(~U64{0});
    Handle file = CreateFileW(settingsPath, 0x80000000, 7, nullptr, 3, 0x80, nullptr);
    if (file == invalid) return;
    Settings next;
    U32 bytes;
    bool ok = ReadFile(file, &next, sizeof(next), &bytes, nullptr) && bytes == sizeof(next);
    CloseHandle(file);
    if (!ok || next.version != 1 || (next.enabled != 0 && next.enabled != 1) ||
        !Valid(next.hand[0]) || !Valid(next.hand[1])) return;
    Guard guard;
    settings = next;
}

void Publish(U64 now) {
    if (!status) return;
    Guard guard;
    _InterlockedIncrement(&status->sequence);
    status->version = 1;
    status->tick = now;
    status->hand[0] = samples[0];
    status->hand[1] = samples[1];
    int count = 0;
    for (const Stick& stick : sticks) if (stick.container) ++count;
    status->discovered = count;
    _InterlockedIncrement(&status->sequence);
}

class Driver final : public vr::Provider {
public:
    vr::InitError Init(vr::DriverContext* context) override {
        vr::InitError error;
        auto log = static_cast<vr::Log*>(context->GetGenericInterface("IVRDriverLog_001", &error));
        properties = static_cast<vr::Properties*>(context->GetGenericInterface("IVRProperties_001", &error));
        Handle module;
        if (!properties || !GetModuleHandleExW(5, reinterpret_cast<const wchar_t*>(&Capture<0>), &module) ||
            !LocateSettings(module)) return vr::InitFailed;
        tls = TlsAlloc();
        if (tls == 0xffffffff) return vr::InitFailed;
        void* input5 = context->GetGenericInterface("IVRDriverInput_005", &error);
        void* input4 = context->GetGenericInterface("IVRDriverInput_004", &error);
        bool version5 = Attach(input5, 0);
        bool version4 = Attach(input4, 1);
        if (!version5 && !version4) {
            if (log) log->Write("No compatible IVRDriverInput_004/_005 scalar interface.");
            return vr::InitFailed;
        }
        LoadSettings();
        shared = CreateFileMappingW(reinterpret_cast<Handle>(~U64{0}), nullptr, 4, 0,
                                   sizeof(Status), L"Local\\QuestStickFilter.v1");
        if (shared) status = static_cast<Status*>(MapViewOfFile(shared, 2, 0, 0, sizeof(Status)));
        {
            Guard guard;
            active = true;
        }
        if (log) log->Write(version5 ? "Scalar filter active on IVRDriverInput_005."
                                    : "Scalar filter active on IVRDriverInput_004.");
        return 0;
    }

    void Cleanup() override {
        {
            Guard guard;
            active = false;
        }
        Detach();
        Publish(0);
    }

    const char* const* GetInterfaceVersions() override {
        static const char* const versions[] = {vr::ProviderVersion, nullptr};
        return versions;
    }

    void RunFrame() override {
        U64 now = GetTickCount64();
        if (now - lastReload >= 250) {
            LoadSettings();
            lastReload = now;
        }
        if (now - lastStatus >= 80) {
            RefreshHands();
            Publish(now);
            lastStatus = now;
        }
    }

    bool ShouldBlockStandbyMode() override { return false; }
    void EnterStandby() override {}
    void LeaveStandby() override {}
};

// Placement construction keeps compiler-managed initializers out of the DLL.
alignas(Driver) unsigned char providerStorage[sizeof(Driver)];
Driver* provider;
}

void* operator new(decltype(sizeof(0)), void* address) noexcept { return address; }
extern "C" int _fltused = 0;
extern "C" __declspec(dllexport) void* HmdDriverFactory(const char* name, int* error) {
    if (name && Equal(name, vr::ProviderVersion)) {
        if (!provider) provider = new (providerStorage) Driver;
        if (error) *error = 0;
        return provider;
    }
    if (error) *error = vr::InterfaceNotFound;
    return nullptr;
}
