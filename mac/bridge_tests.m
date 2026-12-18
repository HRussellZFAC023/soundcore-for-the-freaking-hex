// Compile separately, with the same frameworks as bridge.m. No hardware or network required.
#include <time.h>
#include <stdint.h>
// Drive the production timers deterministically, even just after a Mac reboot.
static uint64_t testNowMs = 86400000ULL;
#define clock_gettime_nsec_np(clockID) (testNowMs * 1000000ULL)
#define main unusedDaemonEntry
#include "bridge.m"
#undef main
#undef clock_gettime_nsec_np
#include <assert.h>

// Make the control tests independent of live audio devices. A deferred start simulates
// the SCO guard until the stop arrives, so reconcile never opens a real microphone.
static bool control(uint8_t type, uint8_t flags) {
    if (type == PKT_START) gCaptureStartDeferred = true;
    return applyClientControlLocked(type, flags, 20000);
}
static void resetControls(void) {
    gClientFd = -1;
    gClientRequestedCapture = gClientCaptureActive = gClientOtherCapture = false;
    gPendantCaptureOwned = gStreaming = gCaptureStartDeferred = false;
    gPcStopGraceUntil = gPcStartPendingUntil = gMacStartPendingUntil = 0;
    gPendingPendantStopSync = false;
    gObservedTypelessRunning = gMacStartDeferred = gMacCancelOnOpen = false;
}
static void testAudio(void) {
    resetControls();
    assert(!control(PKT_CLIENT_STATE, 1 | 4));
    for(int i = 0; i < 100; ++i) {
        assert(!control(PKT_START, 0));
        assert(shouldCaptureLocked() && !isPcBusyLocked(20000));
        assert(!strcmp(derivedActiveDictationTargetLocked(20000), "none"));
        assert(!control(PKT_STOP, 0));
        assert(!shouldCaptureLocked() && !gPendingPendantStopSync);
    }
    // Manual use, plus a real Typeless recording. Only its end should request a sync.
    assert(!control(PKT_START, 0));
    assert(!control(PKT_CLIENT_STATE, 7));
    assert(isPcBusyLocked(20000) && gClientOtherCapture);
    assert(!control(PKT_CLIENT_STATE, 5));
    assert(!isPcBusyLocked(20000) && shouldCaptureLocked());
    assert(control(PKT_STOP, 0));
    assert(!control(PKT_STOP, 0));
    // Either TCP ordering of STOP vs state report is valid.
    resetControls();
    assert(!control(PKT_CLIENT_STATE, 3));
    assert(!control(PKT_START,0));
    assert(!control(PKT_STOP,0));
    assert(isPcBusyLocked(20000));
    assert(control(PKT_CLIENT_STATE,1));
    assert(!control(PKT_CLIENT_STATE,1));
    assert(!isPcBusyLocked(20000));
    // On a pendant START prewarm is cancellable until Typeless actually captures.
    resetControls();
    gPcStartPendingUntil = 28000;
    gPendantCaptureOwned = gPrewarmActive = true;
    assert(!control(PKT_START, 0));
    assert(isPcBusyLocked(20000) && gPrewarmActive && !gClientCaptureActive);
    assert(!control(PKT_CLIENT_STATE, 1 | 8));
    assert(!gPrewarmActive && !isPcBusyLocked(20000));
    assert(control(PKT_STOP, 0));
    assert(!shouldCaptureLocked());
    // A genuine STOP that already came from the hardware should not be bounced back.
    resetControls();
    assert(!control(PKT_CLIENT_STATE, 3));
    gPcStopGraceUntil = 22000;
    assert(!control(PKT_CLIENT_STATE, 1));
    assert(!gPendingPendantStopSync);
    resetControls();
}
static void arm(uint64_t t) {
    gPendingStopEcho = true;
    gPendingStopEchoArmedAtMs = t;
}

// Test the real queue, decoder, timers and recovery policy without connecting
// to a Bluetooth device, querying a mic, posting a key or sleeping in the test.
@interface TestRadio : NSObject
@property BOOL isOpen;
@property BOOL isConnected;
@property unsigned heartbeats, probes, stops;
@end
@implementation TestRadio
- (IOReturn)writeAsync:(void *)buf length:(UInt16)len refcon:(void *)ref {
    const uint8_t *b = buf;
    assert(len >= 8 && b[0] == 0x55 && b[1] == 0xbb);
    if (b[3] == 1 && b[4] == 3) self.heartbeats++;
    else if (b[3] == 1 && b[4] == 1) self.probes++;
    else self.stops++;
    free(ref);
    return kIOReturnSuccess;
}
@end

@interface TestPendant : SoundcorePendantController
@property unsigned soft, hard, taps;
@property BOOL external;
@end
@implementation TestPendant
- (BOOL)isBridgeBusy { return self.external || [self isBridgeInternalBusy]; }
- (void)handlePendantDictationToggle:(uint8_t)v { assert(v == 1); self.taps++; }
- (BOOL)requestSoftReopen:(NSString *)reason {
    if (self.systemSleeping || [self isBridgeBusy]) return [super requestSoftReopen:reason];
    assert(!self.systemSleeping && ![self isBridgeBusy]);
    if (self.lastReopenMs && elapsedMs(nowMs(),self.lastReopenMs) < kSoftReopenBackoffMs) return NO;
    self.soft++;
    self.lastReopenMs = nowMs();
    self.open = NO;
    return YES;
}
- (void)forceCleanBluetoothRfcommReestablish:(NSString *)r {
    assert(!self.systemSleeping && ![self isBridgeBusy]);
    self.hard++;
    self.open = NO;
}
@end

static void tickIdle(TestPendant *p) {
    [p serviceButtonLinkAt:nowMs() online:YES busy:[p isBridgeBusy]];
}
static void completeWrite(TestPendant *p) {
    assert(p.txInFlight);
    [p rfcommChannelWriteComplete:p.channel refcon:NULL status:kIOReturnSuccess];
    p.lastTxCompleteMs = 0;
}
static const unsigned char ack[] = {0xbb,0x55,1,1,3,9,0,0,0x1e};
static void feed(TestPendant *p, const uint8_t *b, size_t n) {
    [p rfcommChannelData:p.channel data:(void *)b length:n];
}
static void feedInfo(TestPendant *p) {
    uint8_t info[31] = {0xbb,0x55,1,1,1,31,0,'3','2','0','0'};
    info[7+17] = info[7+19] = info[7+20] = 1;
    for (unsigned i=0;i<30;i++) info[30] += info[i];
    feed(p,info,sizeof(info));
}
static void testDictationRecovery(void) {
    uint64_t sent=100;
    assert(!consumeLocalFinish(&sent,500,false));
    assert(consumeLocalFinish(&sent,1631,true));
    assert(!consumeLocalFinish(&sent,1700,true));
    sent=100;
    assert(!consumeLocalFinish(&sent,5200,true));
    bool unproven=false;
    assert(!keepT3Link(&unproven,1000,950,990));
    assert(!keepT3Link(&unproven,1000,4000,999));
    assert(keepT3Link(&unproven,1000,4000,4080));
    assert(!keepT3Link(&unproven,9000,12000,12100));
    puts("PASS slow stop, manual finish, expired stop, stale ACK and bounded T3 recovery");
    ManualFinish f={.fromButton=true};
    assert(!finishStep(&f,10,true,false,true));
    assert(!finishStep(&f,4009,false,false,true));
    assert(finishStep(&f,4010,false,false,true));
    assert(!finishStep(&f,4200,false,false,true));
    f=(ManualFinish){.fromButton=true};
    assert(!finishStep(&f,100,true,false,true));
    assert(!finishStep(&f,201,false,true,true));
    assert(!finishStep(&f,5100,false,false,true));
    assert(!finishStep(&f,5200,true,false,true));
    assert(!finishStep(&f,9800,false,false,true));
    puts("PASS manual finish idle recovery, new session cancellation and keyboard isolation");
    gSharedStartSent=100;
    assert(consumeStartReply(1,180) && !consumeStartReply(1,200));
    gSharedStartSent=100;
    assert(!consumeStartReply(0,115) && !consumeStartReply(1,160));
    gSharedStartSent=100;
    assert(!consumeStartReply(1,1200));
    puts("PASS shared microphone start echo, opposite tap, late reply");
    AudioProcessSnapshot shared={.apiAvailable=true,.otherExternalRunning=true};
    assert(blocksPendantStart(shared,false));
    classifySharedInput(&shared,"com.t3tools.t3code.helper");
    assert(!blocksPendantStart(shared,false));
    assert(allowIdleStart(false,false,false,blocksPendantStart(shared,false),true,true));
    assert(blocksPendantStart(shared,true));
    assert(!allowIdleStart(false,true,true,blocksPendantStart(shared,false),true,true));
    classifySharedInput(&shared,"other.recording");
    assert(blocksPendantStart(shared,false));
    shared=(AudioProcessSnapshot){.otherExternalRunning=true};
    classifySharedInput(&shared,"");
    classifySharedInput(&shared,"com.t3tools.t3code.helper");
    assert(blocksPendantStart(shared,false));
    puts("PASS Mac T3 sharing, mixed recorders, unknown input, PC and unrelated capture guards");
    SharedMic t3={0};
    AudioProcessSnapshot app={.otherExternalRunning=true};
    classifySharedInput(&app,"com.t3tools.t3code.helper");
    assert(!blocksPendantStart(app,false));
    assert(!sharedMicStep(&t3,1000,app.otherExternalRunning,false,false,false));
    assert(!sharedMicStep(&t3,7000,app.otherExternalRunning,false,false,false));
    assert(t3.armed);
    assert(!sharedMicStep(&t3,7500,false,false,true,true));
    assert(sharedMicStep(&t3,11500,false,false,true,true));
    assert(!sharedMicStep(&t3,16500,false,false,true,true));
    puts("PASS shared T3 start allowed and one idle recovery without gesture");
    SharedMic m={0};
    assert(!sharedMicStep(&m,100,true,false,false,false));
    assert(!sharedMicStep(&m,350,false,false,true,true) && !m.armed);
    assert(!sharedMicStep(&m,500,true,false,false,false));
    assert(!sharedMicStep(&m,1500,true,false,false,false) && m.armed);
    assert(!sharedMicStep(&m,2000,false,false,true,true));
    assert(!sharedMicStep(&m,5999,false,false,true,true));
    assert(!sharedMicStep(&m,6000,false,false,false,false));
    assert(!sharedMicStep(&m,8000,false,false,true,true));
    assert(!sharedMicStep(&m,12000,false,false,true,false));
    assert(sharedMicStep(&m,13000,false,false,true,true));
    assert(!sharedMicStep(&m,19000,false,false,true,true));
    m=(SharedMic){0,100,true};
    assert(!sharedMicStep(&m,20000,false,true,false,false) && !m.armed);
    assert(!sharedMicStep(&m,21000,true,true,false,false) && !m.opened);
    puts("PASS shared mic release, idle debounce, cooldown, overlapping audio and Hex cancellation");
    uint64_t link=100;
    assert(!refreshInheritedLink(&link,5000,100,true,false));
    assert(!refreshInheritedLink(&link,7000,0,true,false));
    assert(!refreshInheritedLink(&link,8000,100,false,false));
    assert(refreshInheritedLink(&link,9000,100,true,false));
    assert(!refreshInheritedLink(&link,15000,100,true,false));
    link=100;
    assert(!refreshInheritedLink(&link,8000,100,true,true) && !link);
    link=100;
    assert(!refreshInheritedLink(&link,65000,100,true,false) && !link);
    DictationRecovery r = {0};
    assert(recoveryStep(&r,1000,false,true,true)==RecoveryWait);
    assert(recoveryStep(&r,10999,false,true,true)==RecoveryWait);
    assert(recoveryStep(&r,11000,false,false,true)==RecoveryWait);
    assert(recoveryStep(&r,12000,false,true,true)==RecoveryWait);
    assert(recoveryStep(&r,16000,false,true,true)==RecoveryLaunch);
    assert(recoveryStep(&r,19000,false,true,true)==RecoveryWait);
    assert(recoveryStep(&r,20000,true,true,false)==RecoveryWait);
    assert(recoveryStep(&r,21000,true,true,true)==RecoveryAppLink);
    assert(recoveryStep(&r,22000,true,true,true)==RecoveryWait);
    observeMacStart(&r,23000,false,true);
    observeMacStart(&r,28000,false,true);
    assert(recoveryStep(&r,29000,true,true,true)==RecoveryWait);
    assert(recoveryStep(&r,330000,true,true,true)==RecoveryWait);
    observeMacStart(&r,340000,false,true);
    observeMacStart(&r,350000,true,false);
    observeMacStart(&r,360000,false,true);
    assert(recoveryStep(&r,365000,true,true,true)==RecoveryWait);
    observeMacStart(&r,370000,false,true);
    assert(recoveryStep(&r,371000,true,false,true)==RecoveryWait);
    assert(recoveryStep(&r,372000,true,true,true)==RecoveryWait);
    assert(recoveryStep(&r,376000,true,true,true)==RecoveryStartLink);
    for (uint64_t t=380000; t<173180000; t+=2500)
        assert(recoveryStep(&r,t,true,true,true)==RecoveryWait);
    puts("PASS app absence, recording deferral, cooldown, failed starts, 48h idle");
}

static void testButtonLink(void) {
    resetControls();
    // An entire day with no dictation. Checks stay at 3s past minute 15 and a
    // missing ACK on that boundary still gets a quick retry.
    const uint64_t start = 100000;
    uint64_t tx = 0;
    unsigned warmChecks = 0, idleChecks = 0;
    for (uint64_t t=start; t<=start+86400000; t+=250) {
        BOOL warm = t < start+kWarmHeartbeatWindowMs;
        LinkCheck check = nextLinkCheck(t,warm,start,start,tx,0);
        if (check == LinkHeartbeat) {
            if (tx) assert(t-tx == (warm ? 3000 : kColdHeartbeatMs));
            if (warm) warmChecks++; else idleChecks++;
            tx = t;
        } else assert(check == LinkWait);
    }
    assert(warmChecks == 299 && idleChecks == 28501);
    assert(nextLinkCheck(1100,NO,0,1200,0,0) == LinkWait);
    assert(nextLinkCheck(1000000,NO,0,0,997000,1) == LinkHeartbeat);
    assert(nextLinkCheck(1000000,NO,0,0,997000,3) == LinkVerify);
    assert(nextLinkCheck(1000000,NO,0,0,997001,3) == LinkWait);
    assert(nextLinkCheck(130000,NO,0,start,0,0) == LinkHeartbeat);

    TestRadio *radio = [TestRadio new];
    radio.isOpen = radio.isConnected = YES;
    TestPendant *p = [TestPendant new];
    p.channel = (IOBluetoothRFCOMMChannel *)(id)radio;
    p.device = (IOBluetoothDevice *)(id)radio;
    p.open = YES;
    gCachedSoundcoreDev = 1;
    gPendingStopEcho = false;
    p.deviceInfoPending = YES;
    p.deviceInfoProbeStartMs = nowMs();
    uint8_t shortInfo[] = {0xbb,0x55,1,1,1,8,0,0x1b};
    feed(p,shortInfo,sizeof(shortInfo));
    assert(!p.deviceInfoReady && p.deviceInfoPending && !p.lastRxMs);
    feedInfo(p);
    assert(p.deviceInfoReady && !p.deviceInfoPending && p.lastRxMs);
    tickIdle(p); assert(!radio.heartbeats);
    p.lastRxMs -= 31000;
    p.systemSleeping = YES; tickIdle(p); [p ensureConnected]; p.systemSleeping = NO;
    [p serviceButtonLinkAt:nowMs() online:NO busy:NO];
    p.external = YES; tickIdle(p); p.external = NO;
    gClientOtherCapture = true; tickIdle(p); gClientOtherCapture = false;
    gClientRequestedCapture = true; tickIdle(p); gClientRequestedCapture = false;
    gMacStartDeferred = true; tickIdle(p); gMacStartDeferred = false;
    assert(!radio.heartbeats && !p.soft && !p.hard);
    tickIdle(p); assert(radio.heartbeats == 1 && p.missedHeartbeats == 1);
    completeWrite(p);
    feed(p,ack,4); assert(p.missedHeartbeats == 1);
    feed(p,ack+4,5); assert(!p.missedHeartbeats && !p.rxBuf.length);
    // Incomplete old message, valid new tap split into two chunks.
    uint8_t stale[] = {0xbb,0x55,1,1,1,244,0};
    uint8_t tap[] = {0xbb,0x55,1,2,1,9,0,1,0x1e};
    feed(p,stale,sizeof(stale)); p.partialFrameMs -= 2500;
    feed(p,tap,2); feed(p,tap+2,7);
    assert(p.taps == 1 && !p.rxBuf.length);
    // Three attempts, then a device query. A late ACK cancels the verification.
    p.hbWindowActive = YES; p.hbWindowStartMs = nowMs()-kWarmHeartbeatWindowMs;
    for (unsigned n=0;n<3;n++) {
        p.lastHeartbeatTxMs = nowMs()-(n ? 3100 : 31000);
        tickIdle(p); completeWrite(p);
        assert(p.missedHeartbeats == n+1);
    }
    assert(!p.hbWindowActive && radio.heartbeats == 4);
    p.lastHeartbeatTxMs = nowMs()-3100;
    tickIdle(p); completeWrite(p);
    assert(p.deviceInfoPending && radio.probes == 1);
    feed(p,ack,sizeof(ack)); assert(!p.deviceInfoPending && !p.missedHeartbeats);
    p.missedHeartbeats = 3;
    tickIdle(p); completeWrite(p);
    for (int i=0;i<2;i++) {
        p.lastDeviceInfoTxMs -= 1550;
        tickIdle(p); completeWrite(p);
    }
    assert(radio.probes == 4);
    // A single timeout during the reconnect cooldown cannot consume three tries.
    p.lastReopenMs = nowMs();
    p.deviceInfoProbeStartMs -= 5000;
    for (int n=0;n<100;n++) tickIdle(p);
    assert(!p.soft && !p.hard && !p.consecutiveFailures && p.pendingReopenReason);
    feed(p,ack,sizeof(ack));
    assert(!p.pendingReopenReason && !p.deviceInfoPending);
    // Busy client cancels a probe instead of timing it out during a call.
    p.deviceInfoPending = YES; p.external = YES; tickIdle(p); p.external = NO;
    assert(!p.deviceInfoPending && !p.soft);
    // The GUI refresh cannot survive an old connection or run during capture.
    gClientFd = 1; gClientGen = 7; p.lastReopenMs = 0;
    [p refreshButtonForClient:6 requestedAt:nowMs()];
    [p refreshButtonForClient:7 requestedAt:nowMs()-2000];
    gClientOtherCapture = true;
    [p refreshButtonForClient:7 requestedAt:nowMs()];
    assert(!p.pendingReopenReason);
    gClientOtherCapture = false;
    p.external = YES;
    [p refreshButtonForClient:7 requestedAt:nowMs()];
    assert(!p.pendingReopenReason);
    p.external = NO;
    p.txInFlight = YES;
    [p refreshButtonForClient:7 requestedAt:nowMs()];
    p.txInFlight = NO;
    assert(!p.soft);
    [p refreshButtonForClient:7 requestedAt:nowMs()];
    assert(p.soft == 1 && p.trayRefreshGen == 7);
    p.open = YES; feedInfo(p); assert(!p.trayRefreshGen);
    gClientFd = -1;
    // Missing channel callback and two failed replacement channels. No
    // Bluetooth reset before the third distinct failure.
    radio.isOpen = NO;
    p.lastHeartbeatTxMs = nowMs()-31000;
    tickIdle(p);
    assert(p.pendingReopenReason && !p.consecutiveFailures);
    p.lastReopenMs = 0;
    tickIdle(p); assert(p.soft == 2 && p.consecutiveFailures == 1);
    for (int n=0;n<2;n++) {
        p.open = YES; p.deviceInfoReady = NO; p.deviceInfoPending = YES;
        p.deviceInfoProbeStartMs = nowMs()-5000; p.lastReopenMs = 0;
        tickIdle(p);
        assert(p.hard == (unsigned)n);
    }
    assert(p.soft == 3 && p.hard == 1 && !radio.stops);
    gCachedSoundcoreDev = kAudioObjectUnknown;
    puts("PASS 24h clock simulation, 15min boundary, missed replies, malformed frames, stale partial data, late ACKs, busy/sleep, tray refresh and bounded reopens");
}
static void testLongConnection(void) {
    resetControls();
    gCachedSoundcoreDev = 1;
    TestRadio *radio = [TestRadio new];
    radio.isOpen = radio.isConnected = YES;
    TestPendant *p = [TestPendant new];
    p.channel = (IOBluetoothRFCOMMChannel *)(id)radio;
    p.device = (IOBluetoothDevice *)(id)radio;
    p.open = YES;
    feedInfo(p);
    const uint64_t beginning = nowMs();
    // 48 hours through the real scheduler, writer and decoder. Simulate 16
    // sessions, a lost response every 53 writes and one verification round.
    unsigned missing = 0, verified = 0, replies = 0, fast = 0, slow = 0;
    for (unsigned tick=1; tick<=48*3600*4; ++tick) {
        testNowMs += 250;
        const unsigned phase = tick % (3*3600*4);
        if (phase == 400) {
            gClientRequestedCapture = true;
            [p onDictationStarted];
        }
        if (phase == 480) {
            gClientRequestedCapture = false;
            [p onDictationStopped];
        }
        tickIdle(p);
        assert(!p.hard && !p.soft && !p.pendingReopenReason);
        if (!p.txInFlight) continue;
        assert(!gClientRequestedCapture);
        BOOL heartbeat = [p.txInFlightTag isEqual:@"heartbeat"];
        completeWrite(p);
        if (!heartbeat) {
            assert(p.deviceInfoPending && p.missedHeartbeats==3);
            ++verified; feedInfo(p);
        } else {
            if (p.hbWindowActive) fast++; else slow++;
            if ((radio.heartbeats>=710 && radio.heartbeats<=712) || radio.heartbeats%53==0) {
                ++missing; continue;
            }
            ++replies; feed(p,ack,sizeof(ack));
        }
    }
    assert(nowMs()-beginning==48*3600*1000ULL && fast==16*299 && slow>52000);
    assert(verified==1 && radio.heartbeats==replies+missing && radio.probes==1 && !radio.stops && !p.taps);
    assert(elapsedMs(nowMs(),p.lastRxMs) <= 6000);
    // A timer queuing a heartbeat just before an app opens a microphone must
    // never put that item on the wire or count the suppressed write as a miss.
    unsigned before=radio.heartbeats;
    p.txInFlight=YES;
    [p sendHeartbeatNow];
    assert(p.txQueue.count==1);
    gClientOtherCapture=true;
    p.txInFlight=NO;
    [p pumpTxQueue];
    assert(!p.txQueue.count && radio.heartbeats==before && !p.missedHeartbeats);
    gClientOtherCapture=false;
    // Sleep cancels incomplete frames and the outstanding probes without
    // querying a live device. Status path and client are unset throughout.
    p.deviceInfoPending=YES;
    feed(p,ack,3);
    [p onSystemWillSleep:nil];
    assert(p.systemSleeping && !p.deviceInfoPending && !p.rxBuf.length);
    testNowMs+=3600000;
    tickIdle(p);
    assert(radio.heartbeats==before && !p.soft && !p.hard && !p.taps);
    gCachedSoundcoreDev=kAudioObjectUnknown;
    printf("PASS 48h, 16 sessions, %u fast and %u idle checks, %u lost replies, %u verification probes, zero unintended reopens\n",
           fast,slow,missing,verified);
}
int main(void) {
    @autoreleasepool {
        uint64_t delays[] = {0,158,449,450,480,521,605,633,759,981,1013,1073,kStopReplyWindowMs};
        for (int i = 0; i < (int)(sizeof delays / sizeof delays[0]); ++i) {
            arm(5000);
            assert(consumeStopReply(0,5000+delays[i]));
            assert(!consumeStopReply(0,5001+delays[i]));
        }
        arm(10); assert(!consumeStopReply(0,11+kStopReplyWindowMs));
        arm(20); assert(!consumeStopReply(1,35)); assert(!consumeStopReply(0,220));
        arm(20); assert(!consumeStopReply(2,35)); assert(!consumeStopReply(0,230));
        arm(30); assert(!consumeStopReply(0xfe,50)); assert(consumeStopReply(0,210));
        assert(allowIdleStart(false,false,false,false,true,true));
        assert(allowIdleStart(true,true,false,false,true,false));
        assert(!allowIdleStart(true,false,false,false,true,true));
        assert(!allowIdleStart(false,true,false,false,true,false));
        for (int pc=0;pc<2;pc++) {
            assert(!allowIdleStart(pc,true,true,false,true,true));
            assert(!allowIdleStart(pc,true,false,true,true,true));
            assert(!allowIdleStart(pc,true,false,false,false,true));
        }
        atomic_store(&gLastSoundcoreAudioStoppedAtMs, 10000ULL);
        assert(computeScoDeadzoneDelayMs(11297, NULL, true) == 1223);
        assert(computeScoDeadzoneDelayMs(11297, NULL, false) == 0);
        assert(computeScoDeadzoneDelayMs(11800, NULL, false) == 720);
        assert(computeScoDeadzoneDelayMs(11199, NULL, true) == 0);
        assert(computeScoDeadzoneDelayMs(11200, NULL, true) == 1320);
        assert(computeScoDeadzoneDelayMs(11800, NULL, true) == 720);
        assert(computeScoDeadzoneDelayMs(12499, NULL, true) == 21);
        assert(computeScoDeadzoneDelayMs(12500, NULL, true) == 0);
        atomic_store(&gLastSoundcoreAudioStoppedAtMs, 0);
        assert(computeScoDeadzoneDelayMs(11297, NULL, true) == 0);
        testAudio();
        testDictationRecovery();
        testButtonLink();
        testLongConnection();
        puts("PASS reply timing, fast start/stop, offline routing, external capture, prewarm, manual T3, mixed clients, STOP ordering");
    }
    return 0;
}
