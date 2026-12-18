// Build this translation unit alone with the bridge libraries, psapi.lib and /SUBSYSTEM:CONSOLE.
// No key events or audio files. --capture exercises the currently installed VB-Cable link.
#include "soundcore_mic_bridge.cpp"
#include <psapi.h>
#include <cassert>
#include <cstdio>

static size_t PrivateBytes() {
    PROCESS_MEMORY_COUNTERS_EX m{};
    if (!GetProcessMemoryInfo(GetCurrentProcess(), reinterpret_cast<PROCESS_MEMORY_COUNTERS*>(&m), sizeof m))
        throw std::runtime_error("Could not measure private memory");
    return m.PrivateUsage;
}

static void RoutingTests() {
    Config config;
    config.host = "192.0.2.1";
    config.fallbackHosts = {"192.0.2.2"};
    assert(IsConfiguredHost(config, config.host));
    assert(IsConfiguredHost(config, "192.0.2.2"));
    assert(!IsConfiguredHost(config, "192.0.2.3"));
    assert(!IsConfiguredHost(config, ""));
    assert(SessionFlags(false,0,0)==0);
    assert(SessionFlags(true,0,0)==VbCableReady);
    assert(SessionFlags(true,0,2)==(VbCableReady|OtherCapture));
    assert(SessionFlags(true,1,1)==(VbCableReady|CaptureActive));
    assert(SessionFlags(true,1,2)==(VbCableReady|CaptureActive|OtherCapture));
    assert(SessionFlags(false,1,1)==CaptureActive);
    NetworkStatus net;
    net.connected = true; net.status = Ready; net.epoch = 2;
    const auto now = Clock::now();
    assert(CanRefreshButton(net,2,false,now));
    assert(!CanRefreshButton(net,1,false,now));
    assert(!CanRefreshButton(net,2,true,now));
    assert(ButtonRefreshText(net,now).empty());
    net.buttonUpdated = now;
    net.buttonResult = ButtonResult::Reconnecting;
    assert(!CanRefreshButton(net,2,false,now+14999ms));
    assert(CanRefreshButton(net,2,false,now+15s));
    assert(ButtonRefreshText(net,now+15s).find(L"unconfirmed")!=std::wstring::npos);
    net.buttonResult = ButtonResult::Ready;
    assert(ButtonRefreshText(net,now)==L"Button link reconnected");
    assert(ButtonRefreshText(net,now+31s).empty());
    net.status = Streaming;
    assert(!CanRefreshButton(net,2,false,now));
    net.status = Ready;
    assert(CurrentAction({1,now,2},net,now));
    assert(!CurrentAction({1,now,1},net,now));
    assert(!CurrentAction({1,now-ActionMaxAge-1ms,2},net,now));
    net.status = Offline;
    assert(!CanRefreshButton(net,2,false,now));
    assert(!CurrentAction({1,now,2},net,now));
    assert(CurrentAction({0,now,2},net,now));
    net.connected = false;
    assert(!CanRefreshButton(net,2,false,now));
    assert(!CurrentAction({0,now,2},net,now));
    std::puts("PASS routing, session ownership, disconnect and stale shortcut checks");
}

static void ExerciseSession(CaptureSessions& sessions, const Endpoint& cap) {
    if (sessions.CountActive(true)) throw std::runtime_error("Capture already active, skipping live test");
    ComPtr<IAudioClient> client;
    if (FAILED(cap.device->Activate(__uuidof(IAudioClient),CLSCTX_ALL,nullptr,
                                      reinterpret_cast<void**>(client.GetAddressOf()))))
        throw std::runtime_error("Could not activate virtual capture endpoint");
    WAVEFORMATEX* raw = nullptr;
    if (FAILED(client->GetMixFormat(&raw))) throw std::runtime_error("No virtual capture format");
    std::unique_ptr<WAVEFORMATEX,decltype(&CoTaskMemFree)> format(raw,&CoTaskMemFree);
    GUID sessionId;
    if (FAILED(CoCreateGuid(&sessionId)) ||
        FAILED(client->Initialize(AUDCLNT_SHAREMODE_SHARED,0,1000000,0,raw,&sessionId)) ||
        FAILED(client->Start())) throw std::runtime_error("Virtual mic test startup failed");
    auto openedAt = Clock::now();
    auto owned = [&] {
        std::vector<DWORD> pids;
        sessions.CountActive(true,&pids);
        return std::find(pids.begin(),pids.end(),GetCurrentProcessId())!=pids.end();
    };
    while (!owned() && Clock::now()-openedAt<2s) Sleep(10);
    if (!owned()) {client->Stop(); throw std::runtime_error("Session notification did not reach tracker");}
    std::printf("PASS live session detected in %lld ms\n",std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now()-openedAt).count());
    // Give the on-demand bridge time to report streaming. Never fetch or retain samples.
    Sleep(2250);
    if (FAILED(client->Stop())) throw std::runtime_error("Virtual mic stop failed");
    auto closedAt = Clock::now();
    while (owned() && Clock::now()-closedAt<2s) Sleep(10);
    if (owned()) throw std::runtime_error("Stale active session");
    std::puts("PASS live manual mic close");
}

int main(int argc, char** argv) try {
    RoutingTests();
    if (argc!=2) return 0;
    const bool testMic = std::string_view(argv[1])=="--capture";
    if (!testMic && std::string_view(argv[1])!="--stress") return 2;
    ComApartment com;
    if (FAILED(com.result)) return 3;
    const auto device = CableCapture(ActiveEndpoints(AudioDevices().Get(),eCapture));
    if (!device) throw std::runtime_error("No virtual cable");
    Handle wake(CreateEventW(nullptr,FALSE,FALSE,nullptr));
    CaptureSessions sessions(wake);
    sessions.Attach(device);
    if (testMic) {
        ExerciseSession(sessions,device);
        return 0;
    }
    const auto poll = [&] {
        std::vector<DWORD> procs;
        sessions.CountActive(true,&procs);
    };
    for (unsigned i=0;i<500;i++) poll();
    const size_t initial = PrivateBytes();
    const auto begin = Clock::now();
    for(unsigned step=1;step<=10;step++) {
        for(unsigned j=0;j<10000;j++) poll();
        const long long delta = static_cast<long long>(PrivateBytes())-static_cast<long long>(initial);
        std::printf("%u polls, delta %+lld KiB\n",step*10000,delta/1024);
        std::fflush(stdout);
        if (delta > 2*1024*1024) throw std::runtime_error("Session poll memory growth");
        if (Clock::now()-begin>120s) throw std::runtime_error("Session poll stress timeout");
    }
    std::puts("PASS 100,000 session polls");
    return 0;
} catch(const std::exception& e) {
    std::fprintf(stderr,"FAIL %s\n",e.what());
    return 1;
}
