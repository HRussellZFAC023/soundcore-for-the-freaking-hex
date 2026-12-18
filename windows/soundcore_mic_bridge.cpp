#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <shellapi.h>
#include <avrt.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <audiopolicy.h>
#include <functiondiscoverykeys_devpkey.h>
#include <ksmedia.h>
#include <wrl/client.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <charconv>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <cwctype>
#include <exception>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <initializer_list>
#include <iostream>
#include <map>
#include <memory>
#include <string_view>
#include <utility>
#include <mutex>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

using Microsoft::WRL::ComPtr;
using namespace std::chrono_literals;
using Clock = std::chrono::steady_clock;
namespace fs = std::filesystem;

constexpr unsigned SourceRate = 16000;
constexpr unsigned SamplesPerFrame = 320;
constexpr BYTE Hello = 0x01, Start = 0x02, Stop = 0x03, Ping = 0x04;
constexpr BYTE Welcome = 0x10, Status = 0x11, Audio = 0x12, Pong = 0x13;
constexpr BYTE PKT_CLIENT_STATE = 0x05, PKT_DICTATE_ACTION = 0x14;
constexpr BYTE PKT_BUTTON_REFRESH = 0x06, PKT_BUTTON_RESULT = 0x15;
// SESSION flags are independent of the START/STOP commands that carry generic audio demand.
constexpr BYTE VbCableReady = 0x01, CaptureActive = 0x02, OtherCapture = 0x04, StartRejected = 0x08;
constexpr ULONGLONG StopRetryWindowMs = 1800;
constexpr size_t MaxQueuedActions = 16;
constexpr auto ActionMaxAge = 1500ms;
constexpr ULONGLONG StartPendingTimeoutMs = 8000;
constexpr ULONGLONG ShortcutDebounceMs = 550;
constexpr DWORD TapKeyStaggerMs = 10;
constexpr DWORD TapKeyHoldMs = 140;
constexpr DWORD MicSwitchSettleMs = 80;
enum MacStatus : BYTE { Unknown, Ready, Offline, PermissionRequired, Streaming, Error };

enum class DictateShortcut { CtrlAltD, RightAlt };
constexpr auto PendantShortcut = DictateShortcut::CtrlAltD;

INPUT KeyInput(WORD key, bool up) {
    const auto scan = MapVirtualKeyW(key, MAPVK_VK_TO_VSC_EX);
    INPUT input{};
    input.type = INPUT_KEYBOARD;
    input.ki.wVk = key;
    input.ki.wScan = static_cast<WORD>(scan & 0xff);
    if ((scan >> 8) == 0xe0 || key == VK_RMENU) input.ki.dwFlags |= KEYEVENTF_EXTENDEDKEY;
    if (up) input.ki.dwFlags |= KEYEVENTF_KEYUP;
    return input;
}

bool TapKeys(std::initializer_list<WORD> keys) {
    std::array<INPUT, 3> down{}, up{};
    const auto count = static_cast<UINT>(keys.size());
    UINT index = 0;
    for (const auto key : keys) {
        down[index] = KeyInput(key, false);
        up[count - index - 1] = KeyInput(key, true);
        ++index;
    }
    UINT pressed = 0;
    for (UINT i = 0; i < count; ++i) {
        if (i > 0) Sleep(TapKeyStaggerMs);
        if (SendInput(1, &down[i], sizeof(INPUT)) != 1) break;
        ++pressed;
    }
    if (pressed == count) Sleep(TapKeyHoldMs);
    if (!pressed) return false;
    auto* release = up.data() + count - pressed;
    bool allReleased = true;
    for (UINT i = 0; i < pressed; ++i) {
        if (i > 0) Sleep(TapKeyStaggerMs);
        if (SendInput(1, &release[i], sizeof(INPUT)) != 1 &&
            SendInput(1, &release[i], sizeof(INPUT)) != 1) {
            allReleased = false;
        }
    }
    return pressed == count && allReleased;
}

bool TapDictateShortcut(DictateShortcut shortcut, DWORD modifierWaitMs = 350) {
    const auto deadline = GetTickCount64() + modifierWaitMs;
    for (;;) {
        bool held = false;
        for (const int key : {VK_CONTROL, VK_MENU, VK_SHIFT, VK_LWIN, VK_RWIN, static_cast<int>('D')}) {
            if (GetAsyncKeyState(key) & 0x8000) { held = true; break; }
        }
        if (!held) break;
        if (GetTickCount64() >= deadline) return false;
        Sleep(15);
    }
    if (shortcut == DictateShortcut::RightAlt) return TapKeys({VK_RMENU});
    return TapKeys({VK_LCONTROL, VK_LMENU, 'D'});
}

std::string Utf8(const std::wstring& text) {
    if (text.empty()) return {};
    const int length = static_cast<int>(text.size());
    const int count = WideCharToMultiByte(CP_UTF8, 0, text.data(), length, nullptr, 0, nullptr, nullptr);
    std::string result(count, '\0');
    WideCharToMultiByte(CP_UTF8, 0, text.data(), length, result.data(), count, nullptr, nullptr);
    return result;
}

std::wstring Wide(const std::string& text) {
    if (text.empty()) return {};
    const int length = static_cast<int>(text.size());
    const int count = MultiByteToWideChar(CP_UTF8, 0, text.data(), length, nullptr, 0);
    std::wstring result(count, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, text.data(), length, result.data(), count);
    return result;
}

std::string Quote(const std::string& text) {
    std::string result = "\"";
    constexpr char hex[] = "0123456789abcdef";
    for (const unsigned char ch : text) {
        if (ch == '"' || ch == '\\') result += '\\';
        if (ch < 32) {
            result += "\\u00";
            result += hex[ch >> 4];
            result += hex[ch & 15];
        } else {
            result += static_cast<char>(ch);
        }
    }
    return result + '"';
}

void Print(const std::string& text, DWORD stream = STD_OUTPUT_HANDLE) {
    const HANDLE output = GetStdHandle(stream);
    if (!output || output == INVALID_HANDLE_VALUE) return;
    DWORD written = 0, mode = 0;
    if (GetConsoleMode(output, &mode)) {
        const auto wide = Wide(text);
        WriteConsoleW(output, wide.data(), static_cast<DWORD>(wide.size()), &written, nullptr);
    } else {
        WriteFile(output, text.data(), static_cast<DWORD>(text.size()), &written, nullptr);
    }
}

std::string HResult(HRESULT hr) {
    std::ostringstream out;
    out << "0x" << std::uppercase << std::hex << std::setw(8) << std::setfill('0')
        << static_cast<uint32_t>(hr);
    if (hr == S_OK) out << " (S_OK)";
    return out.str();
}

class Handle {
public:
    explicit Handle(HANDLE value = nullptr) : value_(value) {}
    ~Handle() { if (value_) CloseHandle(value_); }
    Handle(const Handle&) = delete;
    Handle& operator=(const Handle&) = delete;
    operator HANDLE() const { return value_; }
private:
    HANDLE value_;
};

class ComApartment {
public:
    ComApartment() : result(CoInitializeEx(nullptr, COINIT_MULTITHREADED)) {}
    ~ComApartment() { if (SUCCEEDED(result)) CoUninitialize(); }
    HRESULT result;
};

fs::path AppDirectory() {
    std::array<wchar_t, 32768> path{};
    const auto count = GetEnvironmentVariableW(L"LOCALAPPDATA", path.data(), static_cast<DWORD>(path.size()));
    if (!count || count >= path.size()) throw std::runtime_error("LOCALAPPDATA is unavailable");
    return fs::path(path.data()) / L"SoundcoreMicBridge";
}

std::string ReadFileText(const fs::path& path) {
    std::ifstream stream(path, std::ios::binary);
    return {std::istreambuf_iterator<char>(stream), std::istreambuf_iterator<char>()};
}

fs::path TemporaryDirectory() {
    std::array<wchar_t, 32768> path{};
    const auto count = GetEnvironmentVariableW(L"TEMP", path.data(), static_cast<DWORD>(path.size()));
    if (!count || count >= path.size()) throw std::runtime_error("TEMP is unavailable");
    return fs::path(path.data()) / L"agent-ephemeral" / L"soundcore-bridge";
}

std::mutex gLogMutex;
fs::path gLogPath;

void InitBridgeLog(const fs::path& root) {
    std::lock_guard lock(gLogMutex);
    gLogPath = root / L"bridge.log";
}

void LogLine(const std::string& message) {
    std::lock_guard lock(gLogMutex);
    if (gLogPath.empty()) return;
    std::error_code ec;
    if (fs::exists(gLogPath, ec) && fs::file_size(gLogPath, ec) > 256 * 1024) {
        const auto rotated = gLogPath.parent_path() / L"bridge.log.1";
        fs::remove(rotated, ec);
        fs::rename(gLogPath, rotated, ec);
    }
    SYSTEMTIME st{};
    GetSystemTime(&st);
    char ts[32]{};
    std::snprintf(ts, sizeof(ts), "%04u-%02u-%02u %02u:%02u:%02u.%03u ",
                  st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond, st.wMilliseconds);
    std::ofstream out(gLogPath, std::ios::binary | std::ios::app);
    if (out) out << ts << message << "\n";
}

// The staging directory and app directory are on the same volume on this PC.
bool WriteJson(const fs::path& path, const std::string& json) {
    const auto staging = TemporaryDirectory();
    std::error_code error;
    fs::create_directories(staging, error);
    if (error) return false;
    const auto temporary = staging / (path.filename().wstring() + L"." + std::to_wstring(GetCurrentProcessId()) + L".new");
    bool written = false;
    {
        std::ofstream stream(temporary, std::ios::binary | std::ios::trunc);
        stream << json;
        stream.close();
        written = static_cast<bool>(stream);
    }
    const bool moved = written &&
        MoveFileExW(temporary.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != FALSE;
    if (!moved) DeleteFileW(temporary.c_str());
    RemoveDirectoryW(staging.c_str());
    return moved;
}

struct Config {
    std::string host = "";
    std::vector<std::string> fallbackHosts = {};
    unsigned port = 47891;
    unsigned idleGrace = 0;
    unsigned targetJitter = 40;
    unsigned maxJitter = 120;
    bool autoSwitch = false;
    bool pendantSwitchMic = true;
    bool alwaysWarm = false;
};

std::string ReadSynergyRemoteHost() {
    std::ifstream in(L"C:\\ProgramData\\Synergy\\config\\synergy-core.conf", std::ios::binary);
    if (!in) return {};
    std::string line;
    while (std::getline(in, line)) {
        const auto pos = line.find("remoteHost=");
        if (pos == std::string::npos) continue;
        std::string val = line.substr(pos + 11);
        while (!val.empty() && (val.back() == '\r' || val.back() == '\n' || val.back() == ' ' || val.back() == '\t'))
            val.pop_back();
        size_t start = 0;
        while (start < val.size() && (val[start] == ' ' || val[start] == '\t')) ++start;
        val.erase(0, start);
        if (!val.empty() && val != "127.0.0.1" && val != "localhost" && val.find('\0') == std::string::npos)
            return val;
    }
    return {};
}

bool IsConfiguredHost(const Config& config, const std::string& host) {
    return !host.empty() && (host == config.host ||
        std::find(config.fallbackHosts.begin(),config.fallbackHosts.end(),host) != config.fallbackHosts.end());
}

std::vector<std::string> BuildCandidateHosts(const Config& config) {
    std::vector<std::string> out;
    auto pushUnique = [&](const std::string& h) {
        if (h.empty()) return;
        if (std::find(out.begin(), out.end(), h) == out.end()) out.push_back(h);
    };
    const auto preferred = ReadSynergyRemoteHost();
    if (IsConfiguredHost(config, preferred)) pushUnique(preferred);
    pushUnique(config.host);
    for (const auto& fb : config.fallbackHosts) pushUnique(fb);
    return out;
}

class ConfigReader {
public:
    explicit ConfigReader(std::string text) : text_(std::move(text)) {
        if (text_.compare(0, 3, "\xEF\xBB\xBF") == 0) position_ = 3;
    }

    std::map<std::string, std::string> Read() {
        std::map<std::string, std::string> values;
        Require('{');
        if (!Consume('}')) {
            do {
                const auto key = String();
                Require(':');
                SkipSpace();
                const auto first = position_;
                Value(0);
                values[key] = text_.substr(first, position_ - first);
            } while (Consume(','));
            Require('}');
        }
        SkipSpace();
        if (position_ != text_.size()) Invalid();
        return values;
    }

    std::string String() {
        Require('"');
        std::string result;
        while (position_ < text_.size()) {
            const char character = text_[position_++];
            if (character == '"') return result;
            if (static_cast<unsigned char>(character) < 32) Invalid();
            if (character != '\\') {
                result += character;
                continue;
            }
            if (position_ == text_.size()) Invalid();
            const char escape = text_[position_++];
            switch (escape) {
            case '"': case '\\': case '/': result += escape; break;
            case 'b': result += '\b'; break;
            case 'f': result += '\f'; break;
            case 'n': result += '\n'; break;
            case 'r': result += '\r'; break;
            case 't': result += '\t'; break;
            case 'u': {
                std::wstring units(1, CodeUnit());
                if (units[0] >= 0xd800 && units[0] <= 0xdbff) {
                    if (text_.compare(position_, 2, "\\u") != 0) Invalid();
                    position_ += 2;
                    units += CodeUnit();
                    if (units[1] < 0xdc00 || units[1] > 0xdfff) Invalid();
                } else if (units[0] >= 0xdc00 && units[0] <= 0xdfff) {
                    Invalid();
                }
                result += Utf8(units);
                break;
            }
            default: Invalid();
            }
        }
        Invalid();
    }

private:
    [[noreturn]] static void Invalid() { throw std::runtime_error("Invalid config.json"); }
    void SkipSpace() {
        while (position_ < text_.size() && (text_[position_] == ' ' || text_[position_] == '\t' ||
               text_[position_] == '\r' || text_[position_] == '\n')) ++position_;
    }
    bool Consume(char character) {
        SkipSpace();
        if (position_ == text_.size() || text_[position_] != character) return false;
        ++position_;
        return true;
    }
    void Require(char character) { if (!Consume(character)) Invalid(); }
    wchar_t CodeUnit() {
        if (text_.size() - position_ < 4) Invalid();
        unsigned value = 0;
        const auto first = text_.data() + position_;
        const auto converted = std::from_chars(first, first + 4, value, 16);
        if (converted.ec != std::errc{} || converted.ptr != first + 4) Invalid();
        position_ += 4;
        return static_cast<wchar_t>(value);
    }
    void Value(unsigned depth) {
        if (depth == 32) Invalid();
        SkipSpace();
        if (position_ == text_.size()) Invalid();
        if (text_[position_] == '"') {
            String();
        } else if (Consume('{')) {
            if (Consume('}')) return;
            do { String(); Require(':'); Value(depth + 1); } while (Consume(','));
            Require('}');
        } else if (Consume('[')) {
            if (Consume(']')) return;
            do { Value(depth + 1); } while (Consume(','));
            Require(']');
        } else {
            const auto first = text_.data() + position_;
            const std::string_view rest(first, text_.size() - position_);
            for (const std::string_view literal : {"true", "false", "null"}) {
                if (rest.starts_with(literal)) { position_ += literal.size(); return; }
            }
            double number = 0;
            const auto parsed = std::from_chars(first, first + rest.size(), number);
            if (parsed.ec != std::errc{} || !std::isfinite(number)) Invalid();
            position_ += parsed.ptr - first;
        }
    }
    std::string text_;
    size_t position_ = 0;
};

Config LoadConfig(const fs::path& path) {
    Config config;
    if (!fs::exists(path)) return config;
    const auto values = ConfigReader(ReadFileText(path)).Read();
    if (const auto host = values.find("host"); host != values.end()) {
        config.host = ConfigReader(host->second).String();
        if (config.host.empty() || config.host.find('\0') != std::string::npos)
            throw std::runtime_error("Invalid host");
    }
    auto integer = [&](const char* key, unsigned& value, unsigned minimum, unsigned maximum) {
        const auto item = values.find(key);
        if (item == values.end()) return;
        const auto first = item->second.data(), last = first + item->second.size();
        const auto parsed = std::from_chars(first, last, value);
        if (parsed.ec != std::errc{} || parsed.ptr != last || value < minimum || value > maximum)
            throw std::runtime_error(std::string("Invalid config setting: ") + key);
    };
    auto boolean = [&](const char* key, bool& value) {
        const auto item = values.find(key);
        if (item == values.end()) return;
        if (item->second != "true" && item->second != "false")
            throw std::runtime_error(std::string("Invalid config setting: ") + key);
        value = item->second == "true";
    };
    if (const auto fb = values.find("fallback_hosts"); fb != values.end()) {
        std::vector<std::string> hosts;
        const auto& raw = fb->second;
        size_t pos = 0;
        while (pos < raw.size()) {
            const auto q1 = raw.find('"', pos);
            if (q1 == std::string::npos) break;
            const auto q2 = raw.find('"', q1 + 1);
            if (q2 == std::string::npos) break;
            std::string h = raw.substr(q1 + 1, q2 - q1 - 1);
            if (!h.empty()) hosts.push_back(std::move(h));
            pos = q2 + 1;
        }
        if (!hosts.empty()) config.fallbackHosts = std::move(hosts);
    }
    integer("port", config.port, 1, 65535);
    integer("idle_grace_sec", config.idleGrace, 0, 3600);
    integer("target_jitter_ms", config.targetJitter, 1, 1000);
    integer("max_jitter_ms", config.maxJitter, config.targetJitter, 2000);
    boolean("auto_switch_default_mic", config.autoSwitch);
    boolean("pendant_switch_mic", config.pendantSwitchMic);
    boolean("always_warm", config.alwaysWarm);
    return config;
}

bool SaveConfig(const fs::path& path, const Config& config) {
    std::ostringstream json;
    json << std::boolalpha << "{\n  \"host\": " << Quote(config.host) << ",\n  \"fallback_hosts\": [";
    for (size_t i = 0; i < config.fallbackHosts.size(); ++i) {
        if (i) json << ", ";
        json << Quote(config.fallbackHosts[i]);
    }
    json << "],\n  \"port\": " << config.port << ",\n  \"idle_grace_sec\": " << config.idleGrace
         << ",\n  \"target_jitter_ms\": " << config.targetJitter
         << ",\n  \"max_jitter_ms\": " << config.maxJitter
         << ",\n  \"auto_switch_default_mic\": " << config.autoSwitch
         << ",\n  \"pendant_switch_mic\": " << config.pendantSwitchMic
         << ",\n  \"always_warm\": " << config.alwaysWarm << "\n}\n";
    return WriteJson(path, json.str());
}

std::string LoadToken(const fs::path& root) {
    const auto token = ReadFileText(root / L"token");
    if (token.size() != 64 || token.find_first_not_of("0123456789abcdefABCDEF") != std::string::npos)
        throw std::runtime_error("The bridge token must contain exactly 64 ASCII hex characters");
    return token;
}


struct Endpoint {
    std::wstring id;
    std::wstring name;
    ComPtr<IMMDevice> device;
    explicit operator bool() const { return device && !id.empty(); }
};

Endpoint Describe(const ComPtr<IMMDevice>& device) {
    Endpoint endpoint;
    if (!device) return endpoint;
    LPWSTR id = nullptr;
    if (FAILED(device->GetId(&id))) return endpoint;
    endpoint.id = id;
    CoTaskMemFree(id);
    endpoint.device = device;
    ComPtr<IPropertyStore> store;
    if (SUCCEEDED(device->OpenPropertyStore(STGM_READ, &store))) {
        PROPVARIANT name{};
        if (SUCCEEDED(store->GetValue(PKEY_Device_FriendlyName, &name)) && name.vt == VT_LPWSTR && name.pwszVal)
            endpoint.name = name.pwszVal;
        PropVariantClear(&name);
    }
    return endpoint;
}

ComPtr<IMMDeviceEnumerator> AudioDevices() {
    ComPtr<IMMDeviceEnumerator> enumerator;
    const auto hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_INPROC_SERVER,
                                     IID_PPV_ARGS(&enumerator));
    if (FAILED(hr)) throw std::runtime_error("MMDeviceEnumerator: " + HResult(hr));
    return enumerator;
}

std::vector<Endpoint> ActiveEndpoints(IMMDeviceEnumerator* enumerator, EDataFlow flow) {
    std::vector<Endpoint> result;
    ComPtr<IMMDeviceCollection> collection;
    UINT count = 0;
    if (FAILED(enumerator->EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE, &collection)) ||
        FAILED(collection->GetCount(&count))) return result;
    for (UINT index = 0; index < count; ++index) {
        ComPtr<IMMDevice> device;
        if (SUCCEEDED(collection->Item(index, &device))) result.push_back(Describe(device));
    }
    return result;
}

std::wstring Lower(std::wstring value) {
    std::transform(value.begin(), value.end(), value.begin(),
                   [](wchar_t ch) { return static_cast<wchar_t>(std::towlower(ch)); });
    return value;
}

Endpoint FindEndpoint(const std::vector<Endpoint>& endpoints,
                      std::initializer_list<std::wstring> names) {
    for (const auto& name : names) {
        const auto match = Lower(name);
        const auto exact = std::find_if(endpoints.begin(), endpoints.end(), [&](const Endpoint& endpoint) {
            return Lower(endpoint.name) == match;
        });
        if (exact != endpoints.end()) return *exact;
        const auto partial = std::find_if(endpoints.begin(), endpoints.end(), [&](const Endpoint& endpoint) {
            return Lower(endpoint.name).find(match) != std::wstring::npos;
        });
        if (partial != endpoints.end()) return *partial;
    }
    return {};
}

Endpoint CableCapture(const std::vector<Endpoint>& endpoints) {
    return FindEndpoint(endpoints, {L"soundcore Work (Mac Bridge)", L"CABLE Output"});
}

Endpoint CableRender(const std::vector<Endpoint>& endpoints) {
    return FindEndpoint(endpoints, {L"soundcore Work Bridge Sink", L"CABLE Input"});
}

Endpoint ElgatoCapture(const std::vector<Endpoint>& endpoints) {
    return FindEndpoint(endpoints, {L"Microphone (Elgato Wave:3)", L"Elgato Wave:3", L"Elgato"});
}

Endpoint FindEndpointById(const std::vector<Endpoint>& endpoints, const std::wstring& id) {
    if (id.empty()) return {};
    const auto it = std::find_if(endpoints.begin(), endpoints.end(), [&](const Endpoint& ep) {
        return ep.id == id;
    });
    return it != endpoints.end() ? *it : Endpoint{};
}

Endpoint FallbackCapture(const std::vector<Endpoint>& endpoints, const std::wstring& cableId,
                         const std::wstring& preferredId = L"") {
    if (!preferredId.empty() && preferredId != cableId) {
        if (auto preferred = FindEndpointById(endpoints, preferredId)) return preferred;
    }
    if (auto elgato = ElgatoCapture(endpoints); elgato && elgato.id != cableId) return elgato;
    for (const auto& ep : endpoints) {
        if (ep && ep.id != cableId) return ep;
    }
    return {};
}

constexpr ERole Roles[] = {eConsole, eMultimedia, eCommunications};
constexpr const char* RoleNames[] = {"console", "multimedia", "communications"};

Endpoint DefaultEndpoint(IMMDeviceEnumerator* enumerator, EDataFlow flow, ERole role) {
    ComPtr<IMMDevice> device;
    if (FAILED(enumerator->GetDefaultAudioEndpoint(flow, role, &device))) return {};
    return Describe(device);
}

// The placeholder methods preserve the IPolicyConfig vtable preceding SetDefaultEndpoint.
struct __declspec(uuid("f8679f50-850a-41cf-9c72-430f290290c8")) IPolicyConfig : IUnknown {
    virtual HRESULT STDMETHODCALLTYPE GetMixFormat(PCWSTR, WAVEFORMATEX**) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetDeviceFormat(PCWSTR, INT, WAVEFORMATEX**) = 0;
    virtual HRESULT STDMETHODCALLTYPE ResetDeviceFormat(PCWSTR) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDeviceFormat(PCWSTR, WAVEFORMATEX*, WAVEFORMATEX*) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetProcessingPeriod(PCWSTR, INT, PINT64, PINT64) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetProcessingPeriod(PCWSTR, PINT64) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetShareMode(PCWSTR, void*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetShareMode(PCWSTR, void*) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetPropertyValue(PCWSTR, INT, const PROPERTYKEY&, PROPVARIANT*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetPropertyValue(PCWSTR, INT, const PROPERTYKEY&, PROPVARIANT*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDefaultEndpoint(PCWSTR, ERole) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetEndpointVisibility(PCWSTR, INT) = 0;
};

HRESULT SetDefault(IMMDeviceEnumerator* enumerator, const Endpoint& endpoint, EDataFlow allowedFlow,
                   bool reselect = false, int onlyRole = -1) {
    if (!endpoint) return HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
    ComPtr<IMMEndpoint> audioEndpoint;
    auto hr = endpoint.device.As(&audioEndpoint);
    if (FAILED(hr)) return hr;
    EDataFlow flow = eAll;
    hr = audioEndpoint->GetDataFlow(&flow);
    if (FAILED(hr)) return hr;
    if (flow != allowedFlow) return E_ACCESSDENIED;
    const CLSID policyClass = {0x870af99c, 0x171d, 0x4f9e, {0xaf, 0x0d, 0xe6, 0x3d, 0xf4, 0x0c, 0x2b, 0xc9}};
    ComPtr<IPolicyConfig> policy;
    HRESULT result = S_OK;
    for (int index = 0; index < 3; ++index) {
        if (onlyRole >= 0 && onlyRole != index) continue;
        if (!reselect && DefaultEndpoint(enumerator, flow, Roles[index]).id == endpoint.id) continue;
        if (!policy) {
            hr = CoCreateInstance(policyClass, nullptr, CLSCTX_ALL, IID_PPV_ARGS(&policy));
            if (FAILED(hr)) return hr;
        }
        hr = policy->SetDefaultEndpoint(endpoint.id.c_str(), Roles[index]);
        if (FAILED(hr) && SUCCEEDED(result)) result = hr;
    }
    return result;
}

class DeviceNotification final : public IMMNotificationClient {
public:
    explicit DeviceNotification(HANDLE wake) : wake_(wake) {}
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** result) override {
        if (!result) return E_POINTER;
        *result = nullptr;
        if (iid != __uuidof(IUnknown) && iid != __uuidof(IMMNotificationClient)) return E_NOINTERFACE;
        *result = static_cast<IMMNotificationClient*>(this);
        AddRef();
        return S_OK;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++references_; }
    ULONG STDMETHODCALLTYPE Release() override {
        const auto left = --references_;
        if (!left) delete this;
        return left;
    }
    HRESULT STDMETHODCALLTYPE OnDeviceStateChanged(LPCWSTR, DWORD) override { return Changed(); }
    HRESULT STDMETHODCALLTYPE OnDeviceAdded(LPCWSTR) override { return Changed(); }
    HRESULT STDMETHODCALLTYPE OnDeviceRemoved(LPCWSTR) override { return Changed(); }
    HRESULT STDMETHODCALLTYPE OnDefaultDeviceChanged(EDataFlow, ERole, LPCWSTR) override { return Changed(); }
    HRESULT STDMETHODCALLTYPE OnPropertyValueChanged(LPCWSTR, const PROPERTYKEY) override { return Changed(); }
    bool TakeChange() { return changed_.exchange(false); }

private:
    HRESULT Changed() {
        changed_ = true;
        SetEvent(wake_);
        return S_OK;
    }
    HANDLE wake_;
    std::atomic<ULONG> references_{1};
    std::atomic<bool> changed_{true};
};

class SessionNotification final : public IAudioSessionNotification {
public:
    explicit SessionNotification(HANDLE wake) : wake_(wake) {}
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** result) override {
        if (!result) return E_POINTER;
        *result = nullptr;
        if (iid != __uuidof(IUnknown) && iid != __uuidof(IAudioSessionNotification)) return E_NOINTERFACE;
        *result = static_cast<IAudioSessionNotification*>(this);
        AddRef();
        return S_OK;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++references_; }
    ULONG STDMETHODCALLTYPE Release() override {
        const auto left = --references_;
        if (!left) delete this;
        return left;
    }
    HRESULT STDMETHODCALLTYPE OnSessionCreated(IAudioSessionControl* session) override {
        try {
            std::lock_guard lock(mutex_);
            sessions_.emplace_back(session);
        } catch (const std::bad_alloc&) {
            return E_OUTOFMEMORY;
        }
        changed_ = true;
        SetEvent(wake_);
        return S_OK;
    }
    bool TakeChange() { return changed_.exchange(false); }
    std::vector<ComPtr<IAudioSessionControl>> Drain() {
        std::lock_guard lock(mutex_);
        return std::exchange(sessions_, {});
    }
private:
    HANDLE wake_;
    std::atomic<ULONG> references_{1};
    std::atomic<bool> changed_{false};
    std::mutex mutex_;
    std::vector<ComPtr<IAudioSessionControl>> sessions_;
};

class CaptureSessions {
public:
    explicit CaptureSessions(HANDLE wake) : wake_(wake) {}
    ~CaptureSessions() { Detach(); }

    void Attach(const Endpoint& endpoint) {
        if (endpoint.id == endpointId_ && manager_ && registered_ && !reconnect_) return;
        Detach();
        if (!endpoint) return;
        endpointId_ = endpoint.id;
        if (FAILED(endpoint.device->Activate(__uuidof(IAudioSessionManager2), CLSCTX_ALL, nullptr,
                                             reinterpret_cast<void**>(manager_.GetAddressOf())))) return;
        notification_.Attach(new SessionNotification(wake_));
        registered_ = SUCCEEDED(manager_->RegisterSessionNotification(notification_.Get()));
        // Bootstrap once AFTER registering (GetCount enables OnSessionCreated).
        // On this Windows build acquiring another enumerator on every poll with
        // live session references retains ~2.5 KB/poll inside the audio stack.
        // Keep those controls and poll GetState only. New sessions arrive by
        // notification, including ones that open between registration and GetCount.
        reconnect_ = !Snapshot();
        if (!registered_ || reconnect_)
            LogLine("Audio session discovery unavailable; retrying on device scan");
    }

    bool Woke() { return notification_ && notification_->TakeChange(); }

    unsigned CountActive(bool requireAvailable = false, std::vector<DWORD>* processes = nullptr) {
        if (requireAvailable && (!manager_ || !registered_ || reconnect_))
            throw std::runtime_error("Capture session manager is unavailable");
        if (!manager_) return 0;
        if (notification_) for (const auto& session : notification_->Drain())
            if (!Remember(session)) reconnect_ = true;
        unsigned active = 0;
        for (auto item = sessions_.begin(); item != sessions_.end();) {
            AudioSessionState state{};
            const HRESULT hr = item->second->GetState(&state);
            if (FAILED(hr)) reconnect_ = true;
            if (FAILED(hr) || state == AudioSessionStateExpired) {
                item = sessions_.erase(item);
            } else {
                if (state == AudioSessionStateActive) {
                    ++active;
                    if (processes) {
                        ComPtr<IAudioSessionControl2> version2;
                        DWORD pid = 0;
                        if (SUCCEEDED(item->second.As(&version2)) && version2->GetProcessId(&pid) == S_OK)
                            processes->push_back(pid);
                    }
                }
                ++item;
            }
        }
        return active;
    }

private:
    bool Snapshot() {
        ComPtr<IAudioSessionEnumerator> enumerator;
        int count = 0;
        if (FAILED(manager_->GetSessionEnumerator(&enumerator)) || !enumerator ||
            FAILED(enumerator->GetCount(&count))) return false;
        bool complete = true;
        for (int index = 0; index < count; ++index) {
            ComPtr<IAudioSessionControl> session;
            if (FAILED(enumerator->GetSession(index, &session)) || !Remember(session)) complete = false;
        }
        return complete;
    }
    bool Remember(const ComPtr<IAudioSessionControl>& session) {
        ComPtr<IAudioSessionControl2> version2;
        LPWSTR raw = nullptr;
        if (!session || FAILED(session.As(&version2)) ||
            FAILED(version2->GetSessionInstanceIdentifier(&raw)) || !raw) return false;
        const std::unique_ptr<wchar_t, decltype(&CoTaskMemFree)> id(raw, &CoTaskMemFree);
        sessions_.try_emplace(id.get(), session);
        return true;
    }
    void Detach() {
        if (registered_) manager_->UnregisterSessionNotification(notification_.Get());
        registered_ = false;
        reconnect_ = false;
        notification_.Reset();
        manager_.Reset();
        sessions_.clear();
        endpointId_.clear();
    }
    HANDLE wake_;
    bool registered_ = false, reconnect_ = false;
    std::wstring endpointId_;
    ComPtr<IAudioSessionManager2> manager_;
    ComPtr<SessionNotification> notification_;
    std::map<std::wstring, ComPtr<IAudioSessionControl>> sessions_;
};

uint32_t Read32(const BYTE* bytes) {
    return static_cast<uint32_t>(bytes[0]) | (static_cast<uint32_t>(bytes[1]) << 8) |
           (static_cast<uint32_t>(bytes[2]) << 16) | (static_cast<uint32_t>(bytes[3]) << 24);
}

int16_t ReadSample(const BYTE* bytes) {
    const auto value = static_cast<uint16_t>(bytes[0] | (bytes[1] << 8));
    return static_cast<int16_t>(value);
}

class JitterBuffer {
public:
    explicit JitterBuffer(const Config& config)
        : samples_(config.maxJitter * SourceRate / 1000),
          target_(std::max(size_t{2}, static_cast<size_t>(config.targetJitter * SourceRate / 1000))) {}

    void Reset() {
        std::lock_guard lock(mutex_);
        head_ = size_ = 0;
        ++generation_;
    }

    void Push(const BYTE* incoming) {
        std::lock_guard lock(mutex_);
        for (unsigned index = 0; index < SamplesPerFrame; ++index) {
            if (size_ == samples_.size()) Drop(1);
            samples_[(head_ + size_) % samples_.size()] = ReadSample(incoming + index * 2) / 32768.0f;
            ++size_;
        }
    }

    struct Playback {
        explicit Playback(unsigned rate)
            : step(static_cast<double>(SourceRate) / rate), fadeFrames(std::max(1u, rate / 200)) {}
        double step, fraction = 0;
        unsigned fadeFrames, fadeOut = 0, fadeIn = 0;
        uint64_t generation = 0;
        float last = 0, fadeFrom = 0;
        bool running = false;

        void Fade() {
            if (running) {
                fadeFrom = last;
                fadeOut = fadeFrames;
            }
            running = false;
            fraction = 0;
        }
    };

    void Render(BYTE* output, UINT32 frames, unsigned channels, bool floatingPoint, Playback& playback) {
        std::lock_guard lock(mutex_);
        if (playback.generation != generation_) {
            playback.Fade();
            playback.generation = generation_;
        }
        for (UINT32 frame = 0; frame < frames; ++frame) {
            float sample = 0;
            const double position = playback.fraction + playback.step;
            const auto consumed = static_cast<size_t>(position);
            if (playback.running && (size_ < 2 || size_ < consumed)) {
                ++underruns_;
                playback.Fade();
            }
            if (playback.fadeOut) {
                sample = playback.fadeFrom * static_cast<float>(--playback.fadeOut) / playback.fadeFrames;
            } else {
                if (!playback.running && size_ >= std::max(target_, static_cast<size_t>(std::ceil(playback.step)))) {
                    playback.running = true;
                    playback.fadeIn = 0;
                }
                if (playback.running) {
                    const auto first = samples_[head_], second = samples_[(head_ + 1) % samples_.size()];
                    sample = first + (second - first) * static_cast<float>(playback.fraction);
                    Drop(static_cast<size_t>(playback.fraction + playback.step));
                    playback.fraction = playback.fraction + playback.step -
                                        std::floor(playback.fraction + playback.step);
                    if (playback.fadeIn < playback.fadeFrames)
                        sample *= static_cast<float>(++playback.fadeIn) / playback.fadeFrames;
                    playback.last = sample;
                }
            }
            if (floatingPoint) {
                auto* destination = reinterpret_cast<float*>(output) + static_cast<size_t>(frame) * channels;
                std::fill_n(destination, channels, sample);
            } else {
                auto* destination = reinterpret_cast<int16_t*>(output) + static_cast<size_t>(frame) * channels;
                const auto pcm = static_cast<int16_t>(std::clamp(std::lround(sample * 32768.0f), -32768L, 32767L));
                std::fill_n(destination, channels, pcm);
            }
        }
    }

    uint64_t Underruns() const { return underruns_.load(); }

private:
    void Drop(size_t count) {
        head_ = (head_ + count) % samples_.size();
        size_ -= count;
    }
    std::mutex mutex_;
    std::vector<float> samples_;
    const size_t target_;
    size_t head_ = 0, size_ = 0;
    uint64_t generation_ = 0;
    std::atomic<uint64_t> underruns_{0};
};


class RenderWorker {
public:
    RenderWorker(JitterBuffer& jitter, HANDLE statusWake)
        : jitter_(jitter), statusWake_(statusWake), changed_(CreateEventW(nullptr, FALSE, FALSE, nullptr)),
          thread_(&RenderWorker::Run, this) {}
    ~RenderWorker() {
        exiting_ = true;
        SetEvent(changed_);
        thread_.join();
    }

    void Select(const std::wstring& id) {
        {
            std::lock_guard lock(mutex_);
            if (id_ == id) return;
            id_ = id;
        }
        SetEvent(changed_);
    }

    std::atomic<bool> ready{false};
    std::atomic<HRESULT> result{S_OK};

private:
    void Run() {
        ComApartment com;
        if (FAILED(com.result)) { result = com.result; return; }
        while (!exiting_) {
            std::wstring id;
            {
                std::lock_guard lock(mutex_);
                id = id_;
            }
            if (id.empty()) {
                result = S_OK;
                WaitForSingleObject(changed_, INFINITE);
                continue;
            }
            const auto hr = Play(id);
            ready = false;
            result = hr;
            SetEvent(statusWake_);
            if (FAILED(hr)) WaitForSingleObject(changed_, 1000);
        }
    }

    HRESULT Play(const std::wstring& id) {
        ComPtr<IMMDeviceEnumerator> enumerator;
        auto hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_INPROC_SERVER,
                                   IID_PPV_ARGS(&enumerator));
        if (FAILED(hr)) return hr;
        ComPtr<IMMDevice> device;
        if (FAILED(hr = enumerator->GetDevice(id.c_str(), &device))) return hr;
        ComPtr<IAudioClient> client;
        hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                              reinterpret_cast<void**>(client.GetAddressOf()));
        if (FAILED(hr)) return hr;
        WAVEFORMATEX* rawFormat = nullptr;
        if (FAILED(hr = client->GetMixFormat(&rawFormat))) return hr;
        const std::unique_ptr<WAVEFORMATEX, decltype(&CoTaskMemFree)> format(rawFormat, &CoTaskMemFree);
        bool floatingPoint = format->wFormatTag == WAVE_FORMAT_IEEE_FLOAT;
        bool integer = format->wFormatTag == WAVE_FORMAT_PCM;
        if (format->wFormatTag == WAVE_FORMAT_EXTENSIBLE && format->cbSize >= 22) {
            const auto& subtype = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(format.get())->SubFormat;
            floatingPoint = subtype == KSDATAFORMAT_SUBTYPE_IEEE_FLOAT;
            integer = subtype == KSDATAFORMAT_SUBTYPE_PCM;
        }
        if (!((floatingPoint && format->wBitsPerSample == 32) || (integer && format->wBitsPerSample == 16)) ||
            !format->nChannels || !format->nSamplesPerSec ||
            format->nBlockAlign != format->nChannels * format->wBitsPerSample / 8) return AUDCLNT_E_UNSUPPORTED_FORMAT;

        Handle samplesReady(CreateEventW(nullptr, FALSE, FALSE, nullptr));
        if (!samplesReady) return HRESULT_FROM_WIN32(GetLastError());
        hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK,
                                200000, 0, format.get(), nullptr);
        if (FAILED(hr)) return hr;
        if (FAILED(hr = client->SetEventHandle(samplesReady))) return hr;
        UINT32 capacity = 0;
        if (FAILED(hr = client->GetBufferSize(&capacity))) return hr;
        ComPtr<IAudioRenderClient> renderer;
        if (FAILED(hr = client->GetService(IID_PPV_ARGS(&renderer)))) return hr;
        BYTE* destination = nullptr;
        if (FAILED(hr = renderer->GetBuffer(capacity, &destination))) return hr;
        if (FAILED(hr = renderer->ReleaseBuffer(capacity, AUDCLNT_BUFFERFLAGS_SILENT))) return hr;
        if (FAILED(hr = client->Start())) return hr;

        DWORD taskIndex = 0;
        const HANDLE proAudio = AvSetMmThreadCharacteristicsW(L"Pro Audio", &taskIndex);
        ready = true;
        result = S_OK;
        SetEvent(statusWake_);
        JitterBuffer::Playback playback(format->nSamplesPerSec);
        const HANDLE events[] = {changed_, samplesReady};
        while (!exiting_) {
            const auto event = WaitForMultipleObjects(2, events, FALSE, 2000);
            if (event == WAIT_OBJECT_0) {
                std::lock_guard lock(mutex_);
                if (id != id_ || exiting_) break;
                continue;
            }
            if (event != WAIT_OBJECT_0 + 1) { hr = HRESULT_FROM_WIN32(ERROR_TIMEOUT); break; }
            UINT32 padding = 0;
            if (FAILED(hr = client->GetCurrentPadding(&padding))) break;
            const auto available = capacity - std::min(capacity, padding);
            if (!available) continue;
            if (FAILED(hr = renderer->GetBuffer(available, &destination))) break;
            jitter_.Render(destination, available, format->nChannels, floatingPoint, playback);
            if (FAILED(hr = renderer->ReleaseBuffer(available, 0))) break;
        }
        client->Stop();
        if (proAudio) AvRevertMmThreadCharacteristics(proAudio);
        return hr;
    }

    JitterBuffer& jitter_;
    HANDLE statusWake_;
    Handle changed_;
    std::atomic<bool> exiting_{false};
    std::mutex mutex_;
    std::wstring id_;
    std::thread thread_;
};

const char* MacStatusName(BYTE status) {
    switch (status) {
    case Ready: return "ready";
    case Offline: return "device_offline";
    case PermissionRequired: return "mic_permission_required";
    case Streaming: return "streaming";
    case Error: return "error";
    default: return "unknown";
    }
}

bool MacAvailable(BYTE status) { return status == Ready || status == Streaming; }

struct Frame {
    BYTE type = 0, flags = 0;
    std::vector<BYTE> body;
    bool IsAudio() const { return type == Audio && body.size() == 4 + 2 * SamplesPerFrame; }
    std::string Info() const { return {body.begin(), body.end()}; }
};

class Winsock {
public:
    Winsock() {
        WSADATA data{};
        const auto result = WSAStartup(MAKEWORD(2, 2), &data);
        if (result) throw std::runtime_error("WSAStartup: " + std::to_string(result));
    }
    ~Winsock() { WSACleanup(); }
};

enum class Received { FrameReady, NoFrame, Closed };

class Connection {
public:
    ~Connection() { if (socket_ != INVALID_SOCKET) closesocket(socket_); }

    bool ConnectHost(const std::string& host, unsigned port, std::chrono::milliseconds timeoutMs,
                     const std::atomic<bool>& exiting) {
        ADDRINFOW hints{};
        hints.ai_family = AF_UNSPEC;
        hints.ai_socktype = SOCK_STREAM;
        hints.ai_protocol = IPPROTO_TCP;
        PADDRINFOW addresses = nullptr;
        const int error = GetAddrInfoW(Wide(host).c_str(), std::to_wstring(port).c_str(),
                                       &hints, &addresses);
        if (error != 0) return false;
        const std::unique_ptr<ADDRINFOW, decltype(&FreeAddrInfoW)> list(addresses, &FreeAddrInfoW);
        for (auto* address = addresses; address && !exiting; address = address->ai_next) {
            socket_ = socket(address->ai_family, address->ai_socktype, address->ai_protocol);
            if (socket_ == INVALID_SOCKET) continue;
            const BOOL option = TRUE;
            u_long nonblocking = 1;
            if (ioctlsocket(socket_, FIONBIO, &nonblocking) == 0 &&
                setsockopt(socket_, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&option), sizeof(option)) == 0 &&
                setsockopt(socket_, SOL_SOCKET, SO_KEEPALIVE, reinterpret_cast<const char*>(&option), sizeof(option)) == 0) {
                if (connect(socket_, address->ai_addr, static_cast<int>(address->ai_addrlen)) == 0) return true;
                if (WSAGetLastError() == WSAEWOULDBLOCK) {
                    const auto deadline = Clock::now() + timeoutMs;
                    while (!exiting && Clock::now() < deadline) {
                        fd_set writable{}, failed{};
                        FD_SET(socket_, &writable);
                        FD_SET(socket_, &failed);
                        timeval timeout{0, 100000};
                        const int signalled = select(0, nullptr, &writable, &failed, &timeout);
                        if (!signalled) continue;
                        if (signalled > 0 && FD_ISSET(socket_, &writable)) {
                            int socketError = 0, size = sizeof(socketError);
                            if (getsockopt(socket_, SOL_SOCKET, SO_ERROR, reinterpret_cast<char*>(&socketError),
                                           &size) == 0 && socketError == 0) return true;
                        }
                        break;
                    }
                }
            }
            closesocket(socket_);
            socket_ = INVALID_SOCKET;
        }
        return false;
    }

    bool Connect(const Config& config, const std::atomic<bool>& exiting, std::string* connectedHostOut = nullptr) {
        for (const auto& candidate : BuildCandidateHosts(config)) {
            if (exiting) return false;
            if (ConnectHost(candidate, config.port, 800ms, exiting)) {
                if (connectedHostOut) *connectedHostOut = candidate;
                return true;
            }
        }
        return false;
    }

    static bool CanReachHost(const std::string& host, unsigned port, const std::atomic<bool>& exiting) {
        Connection probe;
        return probe.ConnectHost(host, port, 450ms, exiting);
    }

    bool Send(BYTE type, const void* body = nullptr, BYTE size = 0, BYTE flags = 0) {
        std::array<BYTE, 8 + 64> packet{'S', 'M', type, flags, size, 0, 0, 0};
        if (size > 64) return false;
        if (size) std::memcpy(packet.data() + 8, body, size);
        const auto deadline = Clock::now() + 2s;
        int offset = 0;
        while (offset < 8 + size) {
            const auto sent = send(socket_, reinterpret_cast<const char*>(packet.data() + offset),
                                   8 + size - offset, 0);
            if (sent > 0) { offset += sent; continue; }
            if (sent == 0 || WSAGetLastError() != WSAEWOULDBLOCK || Clock::now() >= deadline) return false;
            fd_set ready{};
            FD_SET(socket_, &ready);
            timeval timeout{0, 50000};
            if (select(0, nullptr, &ready, nullptr, &timeout) == SOCKET_ERROR) return false;
        }
        return true;
    }

    Received Receive(Frame& frame, std::chrono::milliseconds wait) {
        const auto found = Parse(frame);
        if (found != Received::NoFrame) return found;
        if (closed_) return Received::Closed;
        if (wait.count() > 0) {
            fd_set readable{};
            FD_SET(socket_, &readable);
            timeval timeout{static_cast<long>(wait.count() / 1000), static_cast<long>(wait.count() % 1000 * 1000)};
            const auto result = select(0, &readable, nullptr, nullptr, &timeout);
            if (result == 0) return Received::NoFrame;
            if (result == SOCKET_ERROR) return Received::Closed;
        }
        std::array<BYTE, 8192> block{};
        const auto count = recv(socket_, reinterpret_cast<char*>(block.data()), static_cast<int>(block.size()), 0);
        if (count <= 0) {
            if (count == SOCKET_ERROR && WSAGetLastError() == WSAEWOULDBLOCK) return Received::NoFrame;
            closed_ = true;
            return Received::Closed;
        }
        if (first_ != 0) {
            bytes_.erase(bytes_.begin(), bytes_.begin() + first_);
            first_ = 0;
        }
        bytes_.insert(bytes_.end(), block.begin(), block.begin() + count);
        return Parse(frame);
    }

    bool RegisterWake(HANDLE event) {
        return WSAEventSelect(socket_, event, FD_READ | FD_CLOSE) == 0;
    }

    bool ResetWake(HANDLE event) {
        WSANETWORKEVENTS events{};
        return WSAEnumNetworkEvents(socket_, event, &events) == 0;
    }

private:
    Received Parse(Frame& frame) {
        if (bytes_.size() - first_ < 8) return Received::NoFrame;
        const auto* packet = bytes_.data() + first_;
        const auto length = Read32(packet + 4);
        if (packet[0] != 'S' || packet[1] != 'M' || length > 65536) return Received::Closed;
        if (bytes_.size() - first_ < 8 + length) return Received::NoFrame;
        frame.type = packet[2];
        frame.flags = packet[3];
        frame.body.assign(packet + 8, packet + 8 + length);
        first_ += 8 + length;
        return Received::FrameReady;
    }

    SOCKET socket_ = INVALID_SOCKET;
    bool closed_ = false;
    std::vector<BYTE> bytes_;
    size_t first_ = 0;
};

uint64_t TimestampMs() {
    return static_cast<uint64_t>(
        std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now().time_since_epoch()).count());
}

struct DictateAction {
    BYTE action;
    Clock::time_point arrived;
    uint64_t connection;
};
enum class ButtonResult : BYTE { Skipped, Reconnecting, Ready, WrongMode };

struct NetworkStatus {
    uint64_t epoch = 0;
    bool connected = false;
    std::string connectedHost;
    BYTE status = Unknown;
    std::string info;
    int64_t rtt = -1;
    Clock::time_point offlineSince = Clock::now();
    uint64_t frames = 0, gaps = 0;
    std::optional<ButtonResult> buttonResult;
    Clock::time_point buttonUpdated{};
};

// A one-shot command must never outlive the connection or wait behind a recording.
bool CanRefreshButton(const NetworkStatus& net, uint64_t epoch, bool audioBusy, Clock::time_point now) {
    const bool pending = net.buttonResult == ButtonResult::Reconnecting && now - net.buttonUpdated < 15s;
    return net.connected && net.epoch == epoch && net.status == Ready && !audioBusy && !pending;
}

std::wstring ButtonRefreshText(const NetworkStatus& net, Clock::time_point now) {
    if (!net.buttonResult || now - net.buttonUpdated > 30s) return {};
    switch (*net.buttonResult) {
        case ButtonResult::Skipped: return L"Button reconnect skipped. Try again when idle.";
        case ButtonResult::Reconnecting: return now - net.buttonUpdated < 15s ? L"Reconnecting button..." : L"Button link unconfirmed";
        case ButtonResult::Ready: return L"Button link reconnected";
        case ButtonResult::WrongMode: return L"Check Soundcore Dictation Mode";
        default: return {};
    }
}

class NetworkWorker {
public:
    NetworkWorker(const Config& config, std::string token, JitterBuffer& jitter, HANDLE statusWake)
        : config_(config), token_(std::move(token)), jitter_(jitter), statusWake_(statusWake),
          command_(CreateEventW(nullptr, FALSE, FALSE, nullptr)), thread_(&NetworkWorker::Run, this) {}
    ~NetworkWorker() { Shutdown(); }

    void Shutdown() {
        exiting_ = true;
        SetEvent(command_);
        if (thread_.joinable()) thread_.join();
    }
    void Request(bool capture) {
        if (capture != requested_.exchange(capture)) SetEvent(command_);
    }
    void ReportClientState(BYTE flags) {
        std::lock_guard lock(mutex_);
        if (flags == clientState_) return;
        clientState_ = flags;
        if (reportingClientState_) {
            clientStateChanges_.push_back(flags);
            SetEvent(command_);
        }
    }
    void RejectStart() {
        std::lock_guard lock(mutex_);
        if (reportingClientState_) {
            clientStateChanges_.push_back(static_cast<BYTE>(clientState_ | StartRejected));
            SetEvent(command_);
        }
    }
    bool RefreshButton(uint64_t epoch) {
        std::lock_guard lock(mutex_);
        auto now = Clock::now();
        if (!reportingClientState_ || !CanRefreshButton(state_, epoch, requested_ ||
                (clientState_ & (CaptureActive | OtherCapture)) || !dictateActions_.empty(), now)) return false;
        state_.buttonResult = ButtonResult::Reconnecting;
        state_.buttonUpdated = now;
        refreshRequested_ = true;
        SetEvent(command_);
        return true;
    }
    std::vector<DictateAction> TakeDictateActions() {
        std::lock_guard lock(mutex_);
        return std::exchange(dictateActions_, {});
    }
    NetworkStatus Snapshot() {
        std::lock_guard lock(mutex_);
        return state_;
    }
private:
    void Disconnect() {
        jitter_.Reset();
        bool wasConnected = false;
        std::string prevHost;
        {
            std::lock_guard lock(mutex_);
            wasConnected = state_.connected;
            prevHost = state_.connectedHost;
            if (state_.connected) state_.offlineSince = Clock::now();
            ++state_.epoch;
            state_.connected = false;
            state_.connectedHost.clear();
            state_.status = Unknown;
            state_.info.clear();
            state_.rtt = -1;
            reportingClientState_ = false;
            refreshRequested_ = false;
            state_.buttonResult.reset();
            clientStateChanges_.clear();
            dictateActions_.clear();
        }
        if (wasConnected) LogLine("Disconnected from " + prevHost);
        SetEvent(statusWake_);
    }

    void Publish(const Frame& frame, BYTE& status, std::optional<uint64_t> sentPing) {
        status = frame.flags;
        {
            std::lock_guard lock(mutex_);
            state_.connected = true;
            state_.status = status;
            if (frame.type != Pong) state_.info = frame.Info();
            if (sentPing) state_.rtt = static_cast<int64_t>(TimestampMs() - *sentPing);
        }
        SetEvent(statusWake_);
    }

    void Run() {
        auto backoff = 1s;
        while (!exiting_) {
            Connection connection;
            bool welcomed = false;
            bool upgrading = false;
            std::string connectedHost;
            if (connection.Connect(config_, exiting_, &connectedHost) && connection.Send(Hello, token_.data(), 64)) {
                {
                    std::lock_guard lock(mutex_);
                    state_.connectedHost = connectedHost;
                }
                ReceiveLoop(connection, welcomed, connectedHost, upgrading);
            }
            Disconnect();
            if (upgrading) { backoff = 1s; continue; }
            if (welcomed) backoff = 1s;
            const auto retryAt = Clock::now() + backoff;
            while (!exiting_ && Clock::now() < retryAt) {
                const auto remaining = std::chrono::ceil<std::chrono::milliseconds>(retryAt - Clock::now());
                if (remaining.count() > 0) WaitForSingleObject(command_, static_cast<DWORD>(remaining.count()));
            }
            backoff = std::min(backoff + 1s, 5s);
        }
    }

    void ReceiveLoop(Connection& connection, bool& welcomed, const std::string& connectedHost, bool& upgrading) {
        Handle socketWake(CreateEventW(nullptr, TRUE, FALSE, nullptr));
        if (!socketWake || !connection.RegisterWake(socketWake)) return;
        const HANDLE events[] = {command_, socketWake};
        auto lastPong = Clock::now(), nextPing = lastPong, welcomeExpires = lastPong + 5s;
        auto nextUpgradeCheck = lastPong + 15s;
        std::optional<uint64_t> latestPing;
        std::optional<uint32_t> lastSequence;
        BYTE status = Unknown;
        bool capturing = false;

        auto resetCaptureState = [&]() {
            jitter_.Reset();
            lastSequence.reset();
        };

        while (!exiting_) {
            const auto now = Clock::now();
            if ((!welcomed && now >= welcomeExpires) || (welcomed && now - lastPong >= 15s)) break;
            if (welcomed) {
                std::vector<BYTE> changes;
                bool refresh = false;
                {
                    std::lock_guard lock(mutex_);
                    changes.swap(clientStateChanges_);
                    if (std::exchange(refreshRequested_, false)) {
                        refresh = !capturing && !requested_ && status == Ready && dictateActions_.empty() &&
                                  !(clientState_ & (CaptureActive | OtherCapture)) &&
                                  Clock::now() - state_.buttonUpdated <= ActionMaxAge;
                        if (!refresh) state_.buttonResult = ButtonResult::Skipped;
                    }
                }
                for (const auto flags : changes) {
                    if (!connection.Send(PKT_CLIENT_STATE, nullptr, 0, flags)) return;
                }
                if (refresh && !connection.Send(PKT_BUTTON_REFRESH)) return;
                if (now >= nextPing) {
                    latestPing = TimestampMs();
                    if (!connection.Send(Ping, &*latestPing, 8)) break;
                    nextPing = now + 5s;
                }
                const bool req = requested_.load();
                if (!req && !capturing && now >= nextUpgradeCheck) {
                    nextUpgradeCheck = now + 15s;
                    const auto preferred = ReadSynergyRemoteHost();
                    if (IsConfiguredHost(config_, preferred) && preferred != connectedHost &&
                        Connection::CanReachHost(preferred, config_.port, exiting_)) {
                        LogLine("Upgrading connection " + connectedHost + " -> " + preferred);
                        upgrading = true;
                        return;
                    }
                }
                const bool wanted = req && MacAvailable(status);
                if (!wanted && capturing) {
                    resetCaptureState();
                    if (!connection.Send(Stop)) break;
                    capturing = false;
                    LogLine("Sent PKT_STOP");
                } else if (wanted && !capturing) {
                    resetCaptureState();
                    if (!connection.Send(Start)) break;
                    capturing = true;
                    LogLine("Sent PKT_START");
                }
            }

            const auto event = WaitForMultipleObjects(2, events, FALSE, 75);
            if (event == WAIT_FAILED) break;
            if (event != WAIT_OBJECT_0 + 1) continue;
            if (!connection.ResetWake(socketWake)) break;

            Frame frame;
            for (unsigned count = 0; count < 128 && !exiting_; ++count) {
                const auto received = connection.Receive(frame, 0ms);
                if (received == Received::Closed) {
                    if (capturing) connection.Send(Stop);
                    return;
                }
                if (received == Received::NoFrame) break;

                if (frame.type == Welcome && !welcomed) {
                    BYTE flags;
                    {
                        std::lock_guard lock(mutex_);
                        reportingClientState_ = true;
                        flags = clientState_;
                    }
                    if (!connection.Send(PKT_CLIENT_STATE, nullptr, 0, flags)) return;
                    welcomed = true;
                    lastPong = Clock::now();
                    Publish(frame, status, {});
                    LogLine("Connected to " + connectedHost + " (" + std::string(MacStatusName(status)) + ")");
                } else if (welcomed && frame.type == Status) {
                    Publish(frame, status, {});
                } else if (welcomed && frame.type == PKT_BUTTON_RESULT && frame.body.empty() && frame.flags <= 3) {
                    std::lock_guard lock(mutex_);
                    if (state_.buttonResult == ButtonResult::Reconnecting && Clock::now() - state_.buttonUpdated < 15s) {
                        state_.buttonResult = static_cast<ButtonResult>(frame.flags);
                        state_.buttonUpdated = Clock::now();
                        SetEvent(statusWake_);
                    }
                } else if (welcomed && frame.type == PKT_DICTATE_ACTION && frame.body.empty() && frame.flags <= 1) {
                    {
                        std::lock_guard lock(mutex_);
                        if (dictateActions_.size() >= MaxQueuedActions) {
                            LogLine("Too many pending dictate actions; resetting connection");
                            return;
                        }
                        dictateActions_.push_back({frame.flags, Clock::now(), state_.epoch});
                    }
                    SetEvent(statusWake_);
                } else if (welcomed && frame.type == Pong && frame.body.size() == 8) {
                    uint64_t echoed = 0;
                    std::memcpy(&echoed, frame.body.data(), 8);
                    if (latestPing && echoed == *latestPing) {
                        lastPong = Clock::now();
                        Publish(frame, status, latestPing);
                        latestPing.reset();
                    }
                } else if (welcomed && capturing && frame.IsAudio()) {
                    const auto sequence = Read32(frame.body.data());
                    {
                        std::lock_guard lock(mutex_);
                        ++state_.frames;
                        if (lastSequence && sequence != *lastSequence + 1) ++state_.gaps;
                    }
                    lastSequence = sequence;
                    jitter_.Push(frame.body.data() + 4);
                }
                if (count == 127) SetEvent(socketWake);
            }
        }
        if (capturing) connection.Send(Stop);
    }

    Config config_;
    std::string token_;
    JitterBuffer& jitter_;
    HANDLE statusWake_;
    Handle command_;
    std::atomic<bool> exiting_{false}, requested_{false};
    std::mutex mutex_;
    NetworkStatus state_;
    BYTE clientState_ = 0;
    bool reportingClientState_ = false;
    bool refreshRequested_ = false;
    std::vector<BYTE> clientStateChanges_;
    std::vector<DictateAction> dictateActions_;
    std::thread thread_;
};


std::string EndpointJson(const Endpoint& endpoint) {
    if (!endpoint) return "null";
    return "{\"id\": " + Quote(Utf8(endpoint.id)) + ", \"name\": " + Quote(Utf8(endpoint.name)) + "}";
}

std::string DevicesJson(IMMDeviceEnumerator* enumerator) {
    std::ostringstream json;
    json << "{\n";
    for (const auto flow : {eCapture, eRender}) {
        const auto flowName = flow == eCapture ? "capture" : "render";
        json << "  \"default_" << flowName << "\": {";
        for (size_t index = 0; index < std::size(Roles); ++index) {
            if (index) json << ", ";
            json << Quote(RoleNames[index]) << ": " << EndpointJson(DefaultEndpoint(enumerator, flow, Roles[index]));
        }
        json << "},\n  \"" << flowName << "\": [";
        bool first = true;
        for (const auto& endpoint : ActiveEndpoints(enumerator, flow)) {
            if (!first) json << ", ";
            json << EndpointJson(endpoint);
            first = false;
        }
        json << (flow == eCapture ? "],\n" : "]\n");
    }
    json << "}\n";
    return json.str();
}

std::string ProcessBaseName(DWORD pid) {
    if (pid == 0) return "system";
    const Handle process(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid));
    std::array<wchar_t, MAX_PATH> path{};
    auto length = static_cast<DWORD>(path.size());
    if (process && QueryFullProcessImageNameW(process, 0, path.data(), &length)) {
        return Utf8(fs::path(path.data()).filename().wstring());
    }
    return "pid-" + std::to_string(pid);
}

bool IsTypelessProcess(DWORD pid) {
    const Handle process(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid));
    std::array<wchar_t, MAX_PATH> path{};
    auto length = static_cast<DWORD>(path.size());
    return process && QueryFullProcessImageNameW(process, 0, path.data(), &length) &&
        Lower(fs::path(path.data()).filename().wstring()) == L"hex.exe";
}

// A shortcut is a toggle. Never send a late STOP to a different or ended recording.
bool CurrentAction(const DictateAction& a, const NetworkStatus& net, Clock::time_point now) {
    return net.connected && net.epoch == a.connection && now >= a.arrived &&
        now - a.arrived <= ActionMaxAge && (!a.action || MacAvailable(net.status));
}

BYTE SessionFlags(bool ready, unsigned typeless, unsigned total) {
    return static_cast<BYTE>((ready ? VbCableReady : 0) | (typeless ? CaptureActive : 0) |
        (total > typeless ? OtherCapture : 0));
}

enum class PendantState { Idle, StartPending, Active };
const char* PendantStateName(PendantState state) {
    switch (state) {
        case PendantState::StartPending: return "start_pending";
        case PendantState::Active: return "active";
        default: return "idle";
    }
}

enum MenuItem : UINT { MenuStatus = 1, MenuSoundcore, MenuElgato, MenuPendantSwitch, MenuAuto, MenuWarm, MenuInstall, MenuQuit, MenuButtonRefresh };
constexpr UINT TrayMessage = WM_APP + 1;

class Daemon {
public:
    Daemon(fs::path root, Config config, const std::string& token)
        : root_(std::move(root)), config_(std::move(config)),
          wake_(CreateEventW(nullptr, FALSE, FALSE, nullptr)), enumerator_(AudioDevices()),
          sessions_(wake_), jitter_(config_), render_(jitter_, wake_), network_(config_, token, jitter_, wake_) {
        notifications_.Attach(new DeviceNotification(wake_));
        notificationsRegistered_ = SUCCEEDED(enumerator_->RegisterEndpointNotificationCallback(notifications_.Get()));
    }

    ~Daemon() {
        network_.Shutdown();
        if (notificationsRegistered_) enumerator_->UnregisterEndpointNotificationCallback(notifications_.Get());
        if (trayAdded_) Shell_NotifyIconW(NIM_DELETE, &tray_);
        if (window_) DestroyWindow(window_);
    }

    int Run(HINSTANCE instance) {
        if (!wake_) throw std::runtime_error("Could not create the daemon wake event");
        Scan();
        RecoverSavedDefaultMic();
        taskbarCreated_ = RegisterWindowMessageW(L"TaskbarCreated");
        WNDCLASSW windowClass{};
        windowClass.lpfnWndProc = WindowProcedure;
        windowClass.hInstance = instance;
        windowClass.lpszClassName = L"SoundcoreMicBridgeTray";
        if (!RegisterClassW(&windowClass)) throw std::runtime_error("Could not register the tray window");
        window_ = CreateWindowExW(0, windowClass.lpszClassName, L"Soundcore Mic Bridge", WS_OVERLAPPED,
                                   0, 0, 0, 0, nullptr, nullptr, instance, this);
        if (!window_) throw std::runtime_error("Could not create the tray window");
        tray_.cbSize = sizeof(tray_);
        tray_.hWnd = window_;
        tray_.uID = 1;
        tray_.uCallbackMessage = TrayMessage;
        tray_.hIcon = LoadIconW(nullptr, IDI_APPLICATION);
        AddIcon();
        LogLine("Daemon started (pendant_switch_mic=" + std::string(config_.pendantSwitchMic ? "true" : "false") +
                ", auto_switch=" + std::string(config_.autoSwitch ? "true" : "false") +
                ", idle_grace=" + std::to_string(config_.idleGrace) + "s)");
        while (!exit_) {
            MSG message{};
            while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
                if (message.message == WM_QUIT) { exit_ = true; break; }
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
            if (exit_) break;
            Update();
            const HANDLE event = wake_;
            if (MsgWaitForMultipleObjects(1, &event, FALSE, 150, QS_ALLINPUT) == WAIT_FAILED) break;
        }
        Finish();
        return 0;
    }

private:
    fs::path SavedDefaultPath() const { return root_ / L"prev_default.txt"; }

    void RestoreRoleDefaults(const std::array<std::wstring, 3>& savedIds, const char* reason) {
        const auto captures = ActiveEndpoints(enumerator_.Get(), eCapture);
        HRESULT res = S_OK;
        for (int role = 0; role < 3; ++role) {
            const auto target = FallbackCapture(captures, capture_.id, savedIds[role]);
            if (target) {
                const auto hr = SetDefault(enumerator_.Get(), target, eCapture, false, role);
                if (FAILED(hr) && SUCCEEDED(res)) res = hr;
            }
        }
        policyResult_ = res;
        std::error_code ec;
        fs::remove(SavedDefaultPath(), ec);
        LogLine(std::string("Restored previous default mic (") + reason + ") hr=" + HResult(res));
    }

    void RecoverSavedDefaultMic() {
        const auto path = SavedDefaultPath();
        std::error_code ec;
        if (!fs::exists(path, ec)) return;
        std::array<std::wstring, 3> savedIds{};
        std::ifstream in(path, std::ios::binary);
        for (int i = 0; i < 3; ++i) {
            std::string line;
            if (std::getline(in, line)) {
                while (!line.empty() && (line.back() == '\r' || line.back() == '\n')) line.pop_back();
                savedIds[i] = Wide(line);
            }
        }
        in.close();
        RestoreRoleDefaults(savedIds, "crash_recovery");
    }

    bool BeginPendantMicSwitch() {
        if (!capture_) return false;
        if (pendantSwitchedMic_) return true;
        const auto captures = ActiveEndpoints(enumerator_.Get(), eCapture);
        const auto fallback = FallbackCapture(captures, capture_.id);
        std::ostringstream persisted;
        for (int role = 0; role < 3; ++role) {
            const auto cur = DefaultEndpoint(enumerator_.Get(), eCapture, Roles[role]);
            savedDefaultIds_[role] = (cur && cur.id != capture_.id) ? cur.id : fallback.id;
            persisted << Utf8(savedDefaultIds_[role]) << "\n";
        }
        WriteJson(SavedDefaultPath(), persisted.str());
        policyResult_ = SetDefault(enumerator_.Get(), capture_, eCapture);
        if (FAILED(policyResult_)) {
            std::error_code ec;
            fs::remove(SavedDefaultPath(), ec);
            LogLine("Failed to switch default mic -> CABLE Output hr=" + HResult(policyResult_));
            return false;
        }
        pendantSwitchedMic_ = true;
        pendantHadTypeless_ = false;
        LogLine("Switched default mic -> CABLE Output for pendant dictation");
        Sleep(MicSwitchSettleMs);
        return true;
    }

    void EndPendantMicSwitch(const char* reason) {
        if (!pendantSwitchedMic_) return;
        pendantSwitchedMic_ = false;
        pendantHadTypeless_ = false;
        RestoreRoleDefaults(savedDefaultIds_, reason);
        savedDefaultIds_ = {};
    }

    void Finish() {
        network_.Shutdown();
        if (pendantSwitchedMic_) {
            EndPendantMicSwitch("daemon_exit");
        } else if (config_.autoSwitch || manualChoice_ == MenuSoundcore) {
            const auto captures = ActiveEndpoints(enumerator_.Get(), eCapture);
            policyResult_ = SetDefault(enumerator_.Get(), FallbackCapture(captures, capture_.id), eCapture);
        }
        LogLine("Daemon stopped");
        SaveStatus(network_.Snapshot(), true);
    }

    static LRESULT CALLBACK WindowProcedure(HWND window, UINT message, WPARAM wParam, LPARAM lParam) {
        if (message == WM_NCCREATE) {
            const auto create = reinterpret_cast<const CREATESTRUCTW*>(lParam);
            SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
        }
        const auto self = reinterpret_cast<Daemon*>(GetWindowLongPtrW(window, GWLP_USERDATA));
        if (self) {
            if (message == TrayMessage && (lParam == WM_RBUTTONUP || lParam == WM_CONTEXTMENU)) {
                self->Menu();
                return 0;
            }
            if (message == WM_CLOSE || (message == WM_ENDSESSION && wParam)) {
                self->exit_ = true;
                if (message == WM_ENDSESSION) self->Finish();
                return 0;
            }
            if (message == WM_QUERYENDSESSION) return TRUE;
            if (message == self->taskbarCreated_ && message) {
                self->AddIcon();
                return 0;
            }
        }
        return DefWindowProcW(window, message, wParam, lParam);
    }

    void AddIcon() {
        tray_.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        const auto tip = TrayStatus(network_.Snapshot());
        wcsncpy_s(tray_.szTip, tip.c_str(), _TRUNCATE);
        trayAdded_ = Shell_NotifyIconW(NIM_ADD, &tray_) != FALSE;
        iconRetry_ = Clock::now() + 5s;
    }

    std::wstring TrayStatus(const NetworkStatus& net) {
        std::wstring text = L"Mac: ";
        text += net.connected ? Wide(MacStatusName(net.status)) : L"disconnected";
        text += L" | VB-Cable: ";
        if (!capture_ && !sink_) text += L"missing";
        else if (!capture_ || !sink_) text += L"incomplete";
        else if (!render_.ready) text += L"connecting";
        else text += L"ready";
        if (net.rtt >= 0) text += L" | RTT: " + std::to_wstring(net.rtt) + L" ms";
        const auto button = ButtonRefreshText(net, Clock::now());
        if (!button.empty()) text += L" | " + button;
        return text;
    }

    void Menu() {
        const HMENU menu = CreatePopupMenu();
        if (!menu) return;
        const auto net = network_.Snapshot();
        AppendMenuW(menu, MF_STRING | MF_GRAYED, MenuStatus, TrayStatus(net).c_str());
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        const bool canRefresh = CanRefreshButton(net, net.epoch, activeSessions_ ||
            pendantState_ != PendantState::Idle, Clock::now());
        AppendMenuW(menu, MF_STRING | (canRefresh ? 0 : MF_GRAYED), MenuButtonRefresh, L"Reconnect Soundcore button");
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING | (capture_ && sink_ && render_.ready && net.connected &&
                    MacAvailable(net.status) ? 0 : MF_GRAYED), MenuSoundcore, L"Use soundcore Work (Lock Default)");
        AppendMenuW(menu, MF_STRING | (elgato_ ? 0 : MF_GRAYED), MenuElgato, L"Use Native PC Mic (Elgato Wave:3)");
        AppendMenuW(menu, MF_STRING | (config_.pendantSwitchMic ? MF_CHECKED : 0), MenuPendantSwitch, L"Switch Mic Only During Pendant Tap");
        AppendMenuW(menu, MF_STRING | (config_.autoSwitch ? MF_CHECKED : 0), MenuAuto, L"Always Lock Soundcore as Default");
        AppendMenuW(menu, MF_STRING | (config_.alwaysWarm ? MF_CHECKED : 0), MenuWarm, L"Always Warm Mode (0ms Wake)");
        AppendMenuW(menu, MF_STRING | (capture_ && sink_ ? MF_GRAYED : 0), MenuInstall, L"Install VB-Cable Driver...");
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, MenuQuit, L"Quit");
        POINT cursor{};
        GetCursorPos(&cursor);
        SetForegroundWindow(window_);
        const UINT command = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY, cursor.x,
                                            cursor.y, 0, window_, nullptr);
        DestroyMenu(menu);
        PostMessageW(window_, WM_NULL, 0, 0);
        if (command == MenuQuit) exit_ = true;
        if (command == MenuButtonRefresh && canRefresh) {
            // The menu may have been open while a capture started or the Mac reconnected.
            RefreshActiveSessions();
            ReportClientState();
            if (!activeSessions_ && pendantState_ == PendantState::Idle && network_.RefreshButton(net.epoch))
                LogLine("Requested Soundcore button reconnect");
        }
        if (command == MenuSoundcore || command == MenuElgato) {
            if (pendantSwitchedMic_) EndPendantMicSwitch("manual_menu");
            manualChoice_ = command == MenuSoundcore ? MenuSoundcore : 0;
            const auto captures = ActiveEndpoints(enumerator_.Get(), eCapture);
            const auto target = command == MenuElgato ? FallbackCapture(captures, capture_.id) : capture_;
            policyResult_ = SetDefault(enumerator_.Get(), target, eCapture);
        }
        if (command == MenuPendantSwitch || command == MenuAuto || command == MenuWarm) {
            auto updated = config_;
            if (command == MenuPendantSwitch) updated.pendantSwitchMic = !updated.pendantSwitchMic;
            if (command == MenuAuto) updated.autoSwitch = !updated.autoSwitch;
            if (command == MenuWarm) updated.alwaysWarm = !updated.alwaysWarm;
            if (SaveConfig(root_ / L"config.json", updated)) {
                config_ = updated;
                if (command == MenuAuto) manualChoice_ = 0;
            } else {
                MessageBoxW(window_, L"Could not save config.json.", L"Soundcore Mic Bridge", MB_OK | MB_ICONERROR);
            }
        }
        if (command == MenuInstall) {
            const auto helper = root_ / L"Install-VBCable.cmd";
            const auto result = ShellExecuteW(window_, L"open", helper.c_str(), nullptr, root_.c_str(), SW_SHOWNORMAL);
            if (reinterpret_cast<INT_PTR>(result) <= 32)
                MessageBoxW(window_, L"Could not open Install-VBCable.cmd.", L"Soundcore Mic Bridge", MB_OK | MB_ICONERROR);
        }
    }

    void Scan() {
        const auto captures = ActiveEndpoints(enumerator_.Get(), eCapture);
        const auto newCapture = CableCapture(captures);
        const auto newSink = CableRender(ActiveEndpoints(enumerator_.Get(), eRender));
        if (newCapture.id != capture_.id || newSink.id != sink_.id) {
            network_.Request(false);
            jitter_.Reset();
            lastDemand_.reset();
        }
        capture_ = newCapture;
        sink_ = newSink;
        elgato_ = FallbackCapture(captures, capture_.id);
        sessions_.Attach(capture_);
        render_.Select(sink_.id);
    }

    DWORD RunHex(const wchar_t* args) {
        const auto exe = root_.parent_path() / L"Programs" / L"Hex" / L"hex.com";
        std::wstring cmd = L"\"" + exe.wstring() + L"\" " + args;
        STARTUPINFOW si{}; si.cb = sizeof(si);
        PROCESS_INFORMATION pi{};
        if (!CreateProcessW(exe.c_str(),cmd.data(),nullptr,nullptr,FALSE,CREATE_NO_WINDOW,
                            nullptr,exe.parent_path().c_str(),&si,&pi)) {
            LogLine("Hex launch failed " + std::to_string(GetLastError()));
            return 1;
        }
        CloseHandle(pi.hThread);
        DWORD rc = 1;
        if (WaitForSingleObject(pi.hProcess,2500)==WAIT_OBJECT_0) GetExitCodeProcess(pi.hProcess,&rc);
        else LogLine("Hex command timed out");
        CloseHandle(pi.hProcess);
        return rc;
    }

    bool TryHex(bool start) {
        DWORD rc = RunHex(start ? L"dictation start" : L"dictation stop");
        if (start && rc==3 && RunHex(L"start")==0) rc=RunHex(L"dictation start");
        if (rc) LogLine("Hex control failed " + std::to_string(rc));
        return rc==0;
    }

    void RefreshActiveSessions() {
        const auto prevTypeless = typelessSessions_;
        std::vector<DWORD> pids;
        activeSessions_ = sessions_.CountActive(false, &pids);
        unsigned typeless = 0;
        std::string nonTypelessSummary;
        for (const auto pid : pids) {
            if (IsTypelessProcess(pid)) {
                ++typeless;
            } else {
                if (!nonTypelessSummary.empty()) nonTypelessSummary += ", ";
                nonTypelessSummary += ProcessBaseName(pid) + " (PID " + std::to_string(pid) + ")";
            }
        }
        typelessSessions_ = typeless;
        if (nonTypelessSummary != lastNonTypelessCapture_) {
            if (!nonTypelessSummary.empty()) {
                LogLine("Non-Hex capture active on CABLE Output: " + nonTypelessSummary);
            } else if (!lastNonTypelessCapture_.empty()) {
                LogLine("Non-Hex capture ended on CABLE Output (" + lastNonTypelessCapture_ + ")");
            }
            lastNonTypelessCapture_ = nonTypelessSummary;
        }
        if (typelessSessions_ > 0 && pendantSwitchedMic_) pendantHadTypeless_ = true;
        if (prevTypeless == 0 && typelessSessions_ > 0) {
            LogLine("Hex capture active on CABLE Output");
            const bool shouldCancel = (pendantState_ == PendantState::StartPending && cancelAfterStart_);
            pendantState_ = PendantState::Active;
            cancelAfterStart_ = false;
            if (shouldCancel) {
                ArmStopRetry(GetTickCount64());
                LogLine("Hex opened with cancelAfterStart armed -> scheduling STOP tap");
            }
        }
        if (prevTypeless > 0 && typelessSessions_ == 0) {
            LogLine("Hex capture ended on CABLE Output");
            pendantState_ = PendantState::Idle;
            cancelAfterStart_ = false;
            pendingCancelTap_ = false;
            if (pendantSwitchedMic_) EndPendantMicSwitch("typeless_ended");
        }
    }

    void ArmStopRetry(ULONGLONG ticks) {
        pendingCancelTap_ = true;
        stopRetryDeadline_ = ticks + StopRetryWindowMs;
    }

    void HandleDictateAction(BYTE action) {
        const auto ticks = GetTickCount64();
        if (action == 1) {
            if (typelessSessions_ > 0 || pendantState_ == PendantState::Active) {
                pendantState_ = PendantState::Active;
                LogLine("Pendant START ignored (Hex already capturing)");
                return;
            }
            if (pendantState_ == PendantState::StartPending) {
                LogLine("Pendant START ignored (already StartPending)");
                return;
            }
            if (!capture_ || !sink_ || !render_.ready || activeSessions_ > 0) {
                LogLine("Pendant START blocked (cable unavailable or in use by another app)");
                network_.RejectStart();
                return;
            }
            const bool needTempSwitch = config_.pendantSwitchMic && !config_.autoSwitch && manualChoice_ != MenuSoundcore;
            bool switchedNow = false;
            if (needTempSwitch) {
                switchedNow = BeginPendantMicSwitch();
            }
            if (TryHex(true)) {
                ++pendantDictateStarts_;
                pendantState_ = PendantState::StartPending;
                startPendingSinceMs_ = GetTickCount64();
                pendingStartEpoch_ = previousEpoch_;
                cancelAfterStart_ = false;
                pendingCancelTap_ = false;
                network_.Request(true);
                LogLine("Pendant START -> Hex command accepted (StartPending 8s)");
            } else {
                if (switchedNow) EndPendantMicSwitch("tap_failed");
                network_.RejectStart();
                LogLine("Pendant START -> Hex command failed");
            }
        } else {
            if (typelessSessions_ > 0) {
                if (TryHex(false)) {
                    ++pendantDictateStops_;
                    cancelAfterStart_ = false;
                    pendingCancelTap_ = false;
                    LogLine("Pendant STOP -> Hex command accepted");
                } else {
                    ArmStopRetry(ticks);
                    LogLine("Pendant STOP deferred (Hex unavailable)");
                }
            } else if (pendantState_ == PendantState::StartPending) {
                cancelAfterStart_ = true;
                LogLine("Pendant STOP during StartPending -> armed cancelAfterStart (no blind tap)");
            } else {
                LogLine("Pendant STOP ignored (Idle; no blind tap)");
                if (pendantSwitchedMic_) EndPendantMicSwitch("pendant_stop_idle");
            }
        }
    }

    void ReportClientState() {
        network_.ReportClientState(SessionFlags(capture_ && sink_ && render_.ready, typelessSessions_, activeSessions_));
    }

    void Update() {
        const auto now = Clock::now();
        bool scanned = false;
        if (notifications_->TakeChange() || now >= nextScan_) {
            Scan();
            scanned = true;
            nextScan_ = now + 5s;
        }
        if (sessions_.Woke() || scanned || now >= nextSessionPoll_) {
            RefreshActiveSessions();
            nextSessionPoll_ = now + 150ms;
        }
        const auto net = network_.Snapshot();
        const bool cableReady = capture_ && sink_ && render_.ready;
        ReportClientState();
        if (!net.connected || !MacAvailable(net.status)) lastDemand_.reset();

        const auto ticks = GetTickCount64();
        const bool lostLink = !net.connected || !MacAvailable(net.status) || !cableReady ||
                              net.epoch != previousEpoch_;
        previousEpoch_ = net.epoch;
        if (lostLink) pendingCancelTap_ = false;
        if (pendantState_ == PendantState::StartPending &&
            (lostLink || (ticks - startPendingSinceMs_) >= StartPendingTimeoutMs)) {
            LogLine(lostLink ? "Pending dictation cancelled (link lost)" : "Typeless did not start within 8s");
            if (net.connected && net.epoch == pendingStartEpoch_) network_.RejectStart();
            pendantState_ = PendantState::Idle;
            cancelAfterStart_ = false;
            pendingCancelTap_ = false;
            if (pendantSwitchedMic_ && typelessSessions_ == 0) EndPendantMicSwitch("start_pending_timeout");
        }
        if (pendingCancelTap_ && typelessSessions_ > 0) {
            RefreshActiveSessions();
            if (!typelessSessions_ || ticks >= stopRetryDeadline_) {
                pendingCancelTap_ = false;
            } else if (TryHex(false)) {
                ++pendantDictateStops_;
                pendingCancelTap_ = false;
                LogLine("Pendant deferred STOP -> Hex command accepted");
            }
        }
        const bool pendantPrearm = (pendantState_ == PendantState::StartPending);
        if (pendantSwitchedMic_ && !net.connected && typelessSessions_ == 0) {
            EndPendantMicSwitch("disconnected");
        }

        const bool demand = activeSessions_ > 0 || config_.alwaysWarm;
        if (demand) lastDemand_ = now;
        const bool request = demand || pendantPrearm ||
            (config_.idleGrace > 0 && lastDemand_ && now - *lastDemand_ < std::chrono::seconds(config_.idleGrace));
        network_.Request(request && cableReady);

        // Only enforce permanent default mic lock if explicitly requested by user (autoSwitch or tray lock).
        if (config_.autoSwitch || manualChoice_ == MenuSoundcore) {
            if (scanned || net.connected != wasConnected_ || net.status != previousMacStatus_ ||
                cableReady != previousCableReady_ || manualChoice_ != previousChoice_) {
                const bool unavailable = (!net.connected && now - net.offlineSince >= 5s) ||
                                         (net.connected && (net.status == Offline || net.status == PermissionRequired ||
                                                            net.status == Error));
                if (unavailable || !cableReady) {
                    const auto captures = ActiveEndpoints(enumerator_.Get(), eCapture);
                    policyResult_ = SetDefault(enumerator_.Get(), FallbackCapture(captures, capture_.id), eCapture);
                } else if (net.connected && MacAvailable(net.status) && cableReady) {
                    policyResult_ = SetDefault(enumerator_.Get(), capture_, eCapture);
                }
            }
        }
        wasConnected_ = net.connected;
        previousMacStatus_ = net.status;
        previousCableReady_ = cableReady;
        previousChoice_ = manualChoice_;

        const auto actions = network_.TakeDictateActions();
        for (const auto& action : actions) {
            RefreshActiveSessions();
            ReportClientState();
            const auto current = network_.Snapshot();
            if (!CurrentAction(action, current, Clock::now()) || current.epoch != net.epoch) {
                if (action.action && current.connected && current.epoch == action.connection) network_.RejectStart();
                LogLine("Ignored expired or disconnected dictate action");
                continue;
            }
            HandleDictateAction(action.action);
        }
        if (!trayAdded_ && now >= iconRetry_) AddIcon();
        const auto tip = TrayStatus(net);
        if (trayAdded_ && tip != tray_.szTip) {
            tray_.uFlags = NIF_TIP;
            wcsncpy_s(tray_.szTip, tip.c_str(), _TRUNCATE);
            Shell_NotifyIconW(NIM_MODIFY, &tray_);
        }
        if (now >= nextStatus_ || scanned || !actions.empty()) {
            SaveStatus(net, false);
            nextStatus_ = now + 500ms;
        }
    }

    void SaveStatus(const NetworkStatus& net, bool stopping) {
        if (stopping && stoppedStatus_) return;
        std::ostringstream json;
        json << std::boolalpha << "{\n  \"running\": " << !stopping
             << ",\n  \"connected\": " << net.connected
             << ",\n  \"connected_host\": " << Quote(net.connected ? net.connectedHost : "")
             << ",\n  \"mac_status\": " << Quote(net.connected ?
                MacStatusName(net.status) : "disconnected") << ",\n  \"mac_info\": " << Quote(net.info)
             << ",\n  \"rtt_ms\": " << (net.rtt >= 0 ? std::to_string(net.rtt) : "null")
             << ",\n  \"vbcable_capture\": " << EndpointJson(capture_)
             << ",\n  \"vbcable_render\": " << EndpointJson(sink_)
             << ",\n  \"wasapi_render_ready\": " << (!stopping && render_.ready)
             << ",\n  \"wasapi_render_hresult\": " << Quote(HResult(render_.result.load()))
             << ",\n  \"active_capture_sessions\": " << (stopping ? 0 : activeSessions_)
             << ",\n  \"typeless_capture_sessions\": " << (stopping ? 0 : typelessSessions_)
             << ",\n  \"pendant_dictate_starts\": " << pendantDictateStarts_
             << ",\n  \"pendant_dictate_stops\": " << pendantDictateStops_
             << ",\n  \"pendant_state\": " << Quote(PendantStateName(pendantState_))
             << ",\n  \"button_refresh\": " << Quote(Utf8(ButtonRefreshText(net, Clock::now())))
             << ",\n  \"pendant_mic_switched\": " << pendantSwitchedMic_
             << ",\n  \"default_capture\": " << EndpointJson(DefaultEndpoint(enumerator_.Get(), eCapture, eConsole))
             << ",\n  \"auto_switch_default_mic\": " << config_.autoSwitch
             << ",\n  \"pendant_switch_mic\": " << config_.pendantSwitchMic
             << ",\n  \"always_warm\": " << config_.alwaysWarm
             << ",\n  \"audio_frames\": " << net.frames << ",\n  \"sequence_gaps\": " << net.gaps
             << ",\n  \"jitter_underruns\": " << jitter_.Underruns()
             << ",\n  \"default_mic_hresult\": " << Quote(HResult(policyResult_)) << "\n}\n";
        const auto contents = json.str();
        if (contents != previousJson_ && WriteJson(root_ / L"status.json", contents)) previousJson_ = contents;
        if (stopping) stoppedStatus_ = true;
    }

    fs::path root_;
    Config config_;
    Handle wake_;
    ComPtr<IMMDeviceEnumerator> enumerator_;
    ComPtr<DeviceNotification> notifications_;
    CaptureSessions sessions_;
    JitterBuffer jitter_;
    RenderWorker render_;
    NetworkWorker network_;
    Endpoint capture_, sink_, elgato_;
    HWND window_ = nullptr;
    NOTIFYICONDATAW tray_{};
    UINT taskbarCreated_ = 0, manualChoice_ = 0, previousChoice_ = 0;
    bool exit_ = false, trayAdded_ = false, notificationsRegistered_ = false, stoppedStatus_ = false;
    bool wasConnected_ = false, previousCableReady_ = false;
    bool pendantSwitchedMic_ = false, pendantHadTypeless_ = false;
    std::array<std::wstring, 3> savedDefaultIds_{};
    BYTE previousMacStatus_ = Unknown;
    unsigned activeSessions_ = 0, typelessSessions_ = 0;
    uint64_t pendantDictateStarts_ = 0, pendantDictateStops_ = 0;
    PendantState pendantState_ = PendantState::Idle;
    ULONGLONG startPendingSinceMs_ = 0, stopRetryDeadline_ = 0;
    uint64_t previousEpoch_ = 0, pendingStartEpoch_ = 0;
    bool cancelAfterStart_ = false, pendingCancelTap_ = false;
    std::string lastNonTypelessCapture_;
    ULONGLONG lastShortcutTapMs_ = 0;
    HRESULT policyResult_ = S_OK;
    std::optional<Clock::time_point> lastDemand_;
    Clock::time_point nextScan_{}, nextSessionPoll_{}, nextStatus_{}, iconRetry_{};
    std::string previousJson_;
};


template <class Predicate>
Frame Await(Connection& connection, std::chrono::milliseconds timeout, Predicate accept, const char* what) {
    const auto deadline = Clock::now() + timeout;
    Frame frame;
    while (Clock::now() < deadline) {
        const auto remaining = std::chrono::ceil<std::chrono::milliseconds>(deadline - Clock::now());
        const auto received = connection.Receive(frame, std::min(remaining, 100ms));
        if (received == Received::Closed) throw std::runtime_error(std::string("Connection closed while waiting for ") + what);
        if (received == Received::FrameReady && accept(frame)) return frame;
    }
    throw std::runtime_error(std::string("Timed out waiting for ") + what);
}

void Authenticate(Connection& connection, const Config& config, const std::string& token, Frame& welcome) {
    const std::atomic<bool> exiting{false};
    if (!connection.Connect(config, exiting)) throw std::runtime_error("TCP connection failed");
    if (!connection.Send(Hello, token.data(), 64)) throw std::runtime_error("HELLO write failed");
    welcome = Await(connection, 5s, [](const Frame& frame) { return frame.type == Welcome; }, "WELCOME");
}

int64_t PingMac(Connection& connection) {
    const auto sent = TimestampMs();
    if (!connection.Send(Ping, &sent, 8)) throw std::runtime_error("PING write failed");
    Await(connection, 4s, [&](const Frame& frame) {
        return frame.type == Pong && frame.body.size() == 8 && std::memcmp(frame.body.data(), &sent, 8) == 0;
    }, "PONG");
    return static_cast<int64_t>(TimestampMs() - sent);
}

void VerifyStopped(Connection& connection) {
    const auto sent = TimestampMs();
    if (!connection.Send(Ping, &sent, 8)) throw std::runtime_error("Post-STOP PING write failed");
    const auto ready = Await(connection, 5s, [&](const Frame& frame) {
        const bool matchingPong = frame.type == Pong && frame.body.size() == 8 &&
                                  std::memcmp(frame.body.data(), &sent, 8) == 0;
        return frame.flags == Ready && (frame.type == Status || matchingPong);
    }, "READY after STOP");
    const auto deadline = Clock::now() + 400ms;
    Frame frame;
    while (Clock::now() < deadline) {
        const auto result = connection.Receive(frame, 40ms);
        if (result == Received::Closed) throw std::runtime_error("Connection closed after STOP");
        if (result == Received::FrameReady && frame.IsAudio()) throw std::runtime_error("Audio arrived after READY");
    }
    Print(std::string("STOP: READY via ") + (ready.type == Status ? "STATUS" : "PONG") +
          "; 0 audio frames during 400 ms after acknowledgment\n");
}

int SelfTest(const Config& config, const std::string& token, double seconds, IMMDeviceEnumerator* enumerator) {
    HRESULT policy = S_OK;
    for (int index = 0; index < 3; ++index) {
        const auto endpoint = DefaultEndpoint(enumerator, eCapture, Roles[index]);
        const auto result = SetDefault(enumerator, endpoint, eCapture, true, index);
        if (FAILED(result) && SUCCEEDED(policy)) policy = result;
        Print(std::string("IPolicyConfig ") + RoleNames[index] + ": " + Utf8(endpoint.name) + " -> " + HResult(result) + "\n");
    }

    Connection connection;
    Frame welcome;
    Authenticate(connection, config, token, welcome);
    Print("WELCOME: " + std::string(MacStatusName(welcome.flags)) + " | " + welcome.Info() + "\n");
    if (!MacAvailable(welcome.flags)) throw std::runtime_error("Mac microphone is not ready");
    if (welcome.Info() != "soundcore Work|16000|1|16")
        throw std::runtime_error("Unexpected microphone format in WELCOME");
    std::array<int64_t, 3> rtt{};
    for (auto& latency : rtt) latency = PingMac(connection);
    Print("PING RTT ms: " + std::to_string(rtt[0]) + ", " + std::to_string(rtt[1]) + ", " +
          std::to_string(rtt[2]) + "\n");

    if (!connection.Send(Start)) throw std::runtime_error("START write failed");
    struct CaptureGuard {
        Connection& connection;
        bool active = true;
        ~CaptureGuard() { if (active) connection.Send(Stop); }
    } guard{connection};

    unsigned peak = 0;
    uint64_t sampleCount = 0, nonzero = 0, gaps = 0, energy = 0;
    uint32_t first = 0, last = 0;
    const auto frameCount = static_cast<unsigned>(std::ceil(seconds * 50.0));
    const auto started = Clock::now();
    for (unsigned index = 0; index < frameCount; ++index) {
        const auto frame = Await(connection, index ? 2s : 8s, [](const Frame& current) {
            if (current.type == Status && (current.flags == Offline || current.flags == PermissionRequired ||
                                           current.flags == Error))
                throw std::runtime_error("Mac capture status: " + current.Info());
            if (current.type == Audio && !current.IsAudio())
                throw std::runtime_error("Unexpected audio frame length: " + std::to_string(current.body.size()));
            return current.IsAudio();
        }, "live audio");
        const auto sequence = Read32(frame.body.data());
        if (!index) first = sequence;
        else if (sequence != last + uint32_t{1}) ++gaps;
        last = sequence;
        for (size_t offset = 4; offset < frame.body.size(); offset += 2) {
            const auto sample = static_cast<int>(ReadSample(frame.body.data() + offset));
            peak = std::max(peak, static_cast<unsigned>(std::abs(sample)));
            energy += static_cast<uint64_t>(sample * sample);
            nonzero += sample != 0;
            ++sampleCount;
        }
    }
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - started).count();
    if (!connection.Send(Stop)) throw std::runtime_error("STOP write failed");
    guard.active = false;
    const double rms = std::sqrt(static_cast<double>(energy) / static_cast<double>(sampleCount));
    std::ostringstream metrics;
    metrics << std::fixed << std::setprecision(2) << "AUDIO: " << frameCount << " frames, " << sampleCount
            << " samples, " << nonzero << " non-zero, sequence " << first << ".." << last
            << ", " << gaps << " gaps, peak " << peak << "/32768, RMS " << rms << "/32768"
            << ", " << elapsed << " ms elapsed\n";
    Print(metrics.str());
    VerifyStopped(connection);
    const bool passed = !gaps && nonzero && SUCCEEDED(policy);
    Print(passed ? "SELF-TEST PASS\n" : "SELF-TEST FAIL\n");
    return passed ? 0 : 1;
}

enum class ToggleTestResult { Passed, RetryShortcut, Failed };

ToggleTestResult TestDictateShortcut(CaptureSessions& sessions, DictateShortcut shortcut) {
    const std::string name = shortcut == DictateShortcut::CtrlAltD ? "LeftCtrl + LeftAlt + D" : "RightAlt";
    const auto before = sessions.CountActive(true);
    Print(name + ": active_capture_sessions before tap = " + std::to_string(before) + "\n");
    if (before != 0) throw std::runtime_error("CABLE Output is already in use");

    struct CancelDictation {
        bool pending = true;
        bool Cancel() {
            pending = !TapKeys({VK_ESCAPE});
            return !pending;
        }
        ~CancelDictation() { if (pending) Cancel(); }
    } cancel;
    if (!TapDictateShortcut(shortcut)) throw std::runtime_error("Could not inject the dictation shortcut cleanly");

    const auto tapped = Clock::now();
    unsigned opened = 0;
    std::vector<DWORD> processes;
    do {
        opened = sessions.CountActive(true, &processes);
        if (opened) break;
        Sleep(20);
    } while (Clock::now() - tapped < 2s);
    const auto openedAt = Clock::now();
    const auto typeless = std::find_if(processes.begin(), processes.end(), IsTypelessProcess);
    auto held = opened;
    while (held && Clock::now() - openedAt < 1200ms) {
        Sleep(20);
        held = sessions.CountActive(true);
    }
    const auto heldMs = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - openedAt).count();
    if (!cancel.Cancel()) throw std::runtime_error("Could not inject Escape to cancel dictation");

    auto active = sessions.CountActive(true);
    const auto cancelDeadline = Clock::now() + 2s;
    while (active && Clock::now() < cancelDeadline) {
        Sleep(20);
        active = sessions.CountActive(true);
    }
    Print("active_capture_sessions after 45 ms tap: 0 -> " + std::to_string(opened) + "\n");
    if (typeless != processes.end()) Print("Capture owner: Typeless.exe (PID " + std::to_string(*typeless) + ")\n");
    if (held) Print("Hands-free capture stayed active for " + std::to_string(heldMs) + " ms after opening\n");
    else Print("Hands-free capture was not sustained\n");
    Print("active_capture_sessions after Escape: " + std::to_string(held) + " -> " + std::to_string(active) + "\n");
    if (active || (opened && typeless == processes.end())) return ToggleTestResult::Failed;
    if (!held) return ToggleTestResult::RetryShortcut;
    Print("DICTATE TOGGLE TEST PASS: " + name + "\n");
    return ToggleTestResult::Passed;
}

int TestDictateToggle(IMMDeviceEnumerator* enumerator) {
    const auto captures = ActiveEndpoints(enumerator, eCapture);
    const auto cable = CableCapture(captures);
    if (!cable) throw std::runtime_error("CABLE Output capture endpoint not found");
    struct RestoreDefaultGuard {
        IMMDeviceEnumerator* en;
        std::array<Endpoint, 3> orig;
        bool active = false;
        ~RestoreDefaultGuard() {
            if (!active) return;
            for (int r = 0; r < 3; ++r) {
                if (orig[r]) SetDefault(en, orig[r], eCapture, false, r);
            }
        }
    } restoreGuard{enumerator, {}, false};
    if (DefaultEndpoint(enumerator, eCapture, eConsole).id != cable.id) {
        for (int r = 0; r < 3; ++r) restoreGuard.orig[r] = DefaultEndpoint(enumerator, eCapture, Roles[r]);
        const auto hr = SetDefault(enumerator, cable, eCapture);
        if (FAILED(hr)) throw std::runtime_error("Could not temporarily switch default mic to CABLE Output: " + HResult(hr));
        restoreGuard.active = true;
        Print("Temporarily switched default capture -> CABLE Output (settle " + std::to_string(MicSwitchSettleMs) + " ms)\n");
        Sleep(MicSwitchSettleMs);
    }
    struct TestWindow {
        HWND previous = GetForegroundWindow();
        HWND window = CreateWindowExW(WS_EX_TOOLWINDOW, L"STATIC", L"Soundcore Mic Bridge shortcut test",
                                      WS_OVERLAPPED | WS_CAPTION, CW_USEDEFAULT, CW_USEDEFAULT, 360, 70,
                                      nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
        ~TestWindow() {
            if (!window) return;
            if (GetForegroundWindow() == window && previous) SetForegroundWindow(previous);
            DestroyWindow(window);
        }
        void Focus() {
            if (!window) throw std::runtime_error("Could not create the shortcut test window");
            ShowWindow(window, SW_SHOWNORMAL);
            SetForegroundWindow(window);
            if (GetForegroundWindow() != window)
                throw std::runtime_error("Could not focus the shortcut test window on the interactive desktop");
            UpdateWindow(window);
        }
    } testWindow;
    const Handle wake(CreateEventW(nullptr, FALSE, FALSE, nullptr));
    if (!wake) throw std::runtime_error("Could not create the capture session wake event");
    CaptureSessions sessions(wake);
    sessions.Attach(cable);
    Print("Capture endpoint: " + Utf8(cable.name) + "\n");
    testWindow.Focus();
    auto result = TestDictateShortcut(sessions, PendantShortcut);
    if (result == ToggleTestResult::RetryShortcut) {
        const auto fallback = PendantShortcut == DictateShortcut::CtrlAltD ? DictateShortcut::RightAlt : DictateShortcut::CtrlAltD;
        testWindow.Focus();
        result = TestDictateShortcut(sessions, fallback);
    }
    if (result == ToggleTestResult::Passed) return 0;
    Print("DICTATE TOGGLE TEST FAIL\n", STD_ERROR_HANDLE);
    return 1;
}

void AttachCliConsole() {
    const HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE), err = GetStdHandle(STD_ERROR_HANDLE);
    AttachConsole(ATTACH_PARENT_PROCESS);
    if (out && out != INVALID_HANDLE_VALUE) SetStdHandle(STD_OUTPUT_HANDLE, out);
    if (err && err != INVALID_HANDLE_VALUE) SetStdHandle(STD_ERROR_HANDLE, err);
}

int Dispatch(HINSTANCE instance, int argc, wchar_t** argv, const fs::path& root) {
    const std::wstring mode = argc > 1 ? argv[1] : L"--tray";
    ComApartment com;
    if (FAILED(com.result)) throw std::runtime_error("COM initialization: " + HResult(com.result));

    if (mode == L"--devices" && argc == 2) {
        Print(DevicesJson(AudioDevices().Get()));
        return 0;
    }
    if (mode == L"--test-dictate-toggle" && argc == 2)
        return TestDictateToggle(AudioDevices().Get());
    if (((mode == L"--switch-elgato" || mode == L"--switch-soundcore") && argc == 2) ||
         (mode == L"--restore-render" && (argc == 3 || argc == 4) && *argv[2])) {
        const auto enumerator = AudioDevices();
        const auto flow = mode == L"--restore-render" ? eRender : eCapture;
        const auto endpoints = ActiveEndpoints(enumerator.Get(), flow);
        Endpoint endpoint;
        int role = -1;
        if (flow == eRender) {
            endpoint = FindEndpoint(endpoints, {argv[2]});
            if (argc == 4) {
                for (int index = 0; index < 3; ++index)
                    if (Wide(RoleNames[index]) == argv[3]) role = index;
                if (role < 0) throw std::runtime_error("Unknown render role");
            }
        } else {
            endpoint = mode == L"--switch-elgato" ? ElgatoCapture(endpoints) : CableCapture(endpoints);
        }
        const auto hr = SetDefault(enumerator.Get(), endpoint, flow, false, role);
        Print("IPolicyConfig " + Utf8(endpoint.name) + ": " + HResult(hr) + "\n");
        return SUCCEEDED(hr) ? 0 : 1;
    }
    if (mode == L"--status" && argc == 2) {
        const auto status = ReadFileText(root / L"status.json");
        if (!status.empty()) { Print(status); return 0; }
        const auto config = LoadConfig(root / L"config.json");
        const Winsock winsock;
        Connection connection;
        Frame welcome;
        Authenticate(connection, config, LoadToken(root), welcome);
        const auto rtt = PingMac(connection);
        Print("{\"connected\": true, \"mac_status\": " + Quote(MacStatusName(welcome.flags)) + ", \"mac_info\": " +
              Quote(welcome.Info()) + ", \"rtt_ms\": " + std::to_string(rtt) + "}\n");
        return 0;
    }
    if (mode == L"--self-test" && argc <= 3) {
        double seconds = 2.5;
        if (argc == 3) {
            const auto argument = Utf8(argv[2]);
            const auto end = argument.data() + argument.size();
            const auto parsed = std::from_chars(argument.data(), end, seconds);
            if (parsed.ec != std::errc{} || parsed.ptr != end || !std::isfinite(seconds) || seconds < 0.02 || seconds > 300)
                throw std::runtime_error("Self-test seconds must be between 0.02 and 300");
        }
        const auto config = LoadConfig(root / L"config.json");
        const Winsock winsock;
        return SelfTest(config, LoadToken(root), seconds, AudioDevices().Get());
    }
    if (mode == L"--tray" && argc <= 2) {
        InitBridgeLog(root);
        SetPriorityClass(GetCurrentProcess(), HIGH_PRIORITY_CLASS);
        const Handle singleton(CreateMutexW(nullptr, FALSE, L"Local\\SoundcoreMicBridgeSingleton"));
        const auto mutexResult = GetLastError();
        if (!singleton) throw std::runtime_error("Could not create the bridge singleton mutex");
        if (mutexResult == ERROR_ALREADY_EXISTS) return 0;
        const auto configPath = root / L"config.json";
        const auto config = LoadConfig(configPath);
        if (!fs::exists(configPath) && !SaveConfig(configPath, config))
            throw std::runtime_error("Could not write config.json");
        const Winsock winsock;
        Daemon daemon(root, config, LoadToken(root));
        return daemon.Run(instance);
    }
    Print("Usage: soundcore-mic-bridge.exe --tray | --self-test [seconds] | --status | --devices |\n"
          "       --test-dictate-toggle | --switch-elgato | --switch-soundcore | --restore-render <substring> [role]\n",
          STD_ERROR_HANDLE);
    return 2;
}

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE, PWSTR, int) {
    int argc = 0;
    const auto argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (!argv) return 1;
    const bool tray = argc == 1 || std::wstring_view(argv[1]) == L"--tray";
    if (!tray) AttachCliConsole();
    int result = 1;
    try {
        result = Dispatch(instance, argc, argv, AppDirectory());
    } catch (const std::exception& error) {
        if (tray) {
            LogLine(std::string("FATAL: ") + error.what());
            OutputDebugStringW(Wide(error.what()).c_str());
        } else {
            Print(std::string("Error: ") + error.what() + "\n", STD_ERROR_HANDLE);
        }
    }
    LocalFree(argv);
    return result;
}

