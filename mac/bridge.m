// Soundcore Mic Bridge (Mac Server + Synergy-Aware Pendant Double-Tap & Shortcut Router)
//
// 1. Audio Bridge & Mac Input Monitoring:
//    Streams live 16 kHz mono s16le PCM audio from the Mac-paired "soundcore Work"
//    Bluetooth microphone on demand over an authenticated TCP connection (direct link, LAN or Tailscale)
//    to the Windows PC virtual microphone receiver (VB-Cable).
//    - Respect macOS input selection unless AutomaticInputRouting is explicitly enabled.
//      Never modifies Default Output EXCEPT reverting away if macOS
//      auto-switches Default Output onto soundcore Work HFP speaker (PENDANT-ADDRESS:output).
//    - Checks AVCaptureDevice microphone authorization BEFORE calling CoreAudio start,
//      preventing coreaudiod global lockups if TCC permission is pending.
//    - Lock-free SPSC ring between real-time AUHAL IOProc and TCP sender thread.
//
// 2. Synergy-Aware Hardware Double-Tap Router (RFCOMM CH 12):
//    Connects to the D3200 SPP/TOTA RFCOMM channel (CH 12). Uses the Typeless
//    3 s post-dictation heartbeat for 15 minutes and a 30 s check at other idle
//    times. Verifies a silent link with getDeviceInfo before reconnecting. Pauses
//    maintenance for live audio on either machine and for system sleep. Listens
//    for physical pendant double-tap dictation frames (0xBB 0x55 ... group 2 cmd 1):
//    - If Synergy cursor is on Windows PC AND PC bridge is connected with VB-Cable ready:
//      pre-warms AUHAL capture immediately and sends PKT_DICTATE_ACTION to Windows PC.
//    - A PC target without a ready receiver is blocked. A local Mac cursor can still
//      start Mac Typeless offline. Audio use by T3 or calls is not a dictation gesture.
//
// 3. Mac Typeless Keyboard Shortcut Router (kCGSessionEventTap):
//    While Synergy cursor is on Mac (atomic gCursorOnPC == 0 from kqueue VNODE watcher):
//    - Right Command tap (<= 400ms) -> F18 (Dictation)
//    - Left Ctrl + Left Option + D/A/T -> F18/F19/F20 (on modifier release)
//    While on Windows PC (gCursorOnPC == 1): passes all keyboard events untouched.
//
// 4. Compositor Cursor Hide (Synergy PC-Active Cursor Shield):
//    While Synergy cursor is on Windows PC (gCursorOnPC == 1 && isSynergyCoreRunning()):
//    - Enables SetsCursorInBackground via dynamic lookup of _CGSDefaultConnection +
//      CGSSetConnectionProperty, applies a 1x1 transparent NSCursor, calls
//      CGDisplayHideCursor(CGMainDisplayID()) with a bounded counter (kMaxHideCount=64),
//      and runs a 50 ms main-queue enforcement timer ONLY while remote (zero CPU on Mac).
//    - Restores balanced CGDisplayShowCursor + arrowCursor +
//      CGAssociateMouseAndMouseCursorPosition(true) on return to Mac, Synergy exit/disconnect,
//      real local click/key fail-safe (ignoring our 0x534D4231 tagged events), or SIGTERM/SIGINT.

#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AudioUnit.h>
#import <Carbon/Carbon.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <IOKit/hidsystem/IOLLEvent.h>

#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <os/lock.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

enum {
    kDefaultPort  = 47891,
    kSampleRate   = 16000,
    kFrameSamples = 320, // 20 ms at 16 kHz
    kFrameBytes   = kFrameSamples * 2, // 640 bytes (int16_t)
    kRingSlots    = 64   // 1.28 s lock-free ring
};

enum PacketType : uint8_t {
    PKT_HELLO          = 0x01,
    PKT_START          = 0x02,
    PKT_STOP           = 0x03,
    PKT_PING           = 0x04,
    PKT_CLIENT_STATE   = 0x05, // flags: bit0=cable ready, bit1=Typeless, bit2=other audio, bit3=START rejected
    PKT_BUTTON_REFRESH = 0x06, // one-shot request from the Windows tray, empty body, no flags
    PKT_WELCOME        = 0x10,
    PKT_STATUS         = 0x11,
    PKT_AUDIO          = 0x12,
    PKT_PONG           = 0x13,
    PKT_DICTATE_ACTION = 0x14, // flags: 1=START, 0=STOP
    PKT_BUTTON_RESULT  = 0x15, // 0=skipped, 1=refreshing, 2=link ready, 3=wrong mode
};

enum BridgeStatus : uint8_t {
    STATUS_READY                   = 1,
    STATUS_DEVICE_OFFLINE          = 2,
    STATUS_MIC_PERMISSION_REQUIRED = 3,
    STATUS_STREAMING               = 4,
    STATUS_ERROR                   = 5,
};

typedef struct __attribute__((packed)) {
    uint8_t  magic[2];
    uint8_t  type;
    uint8_t  flags;
    uint32_t payload_len;
} FrameHeader;

typedef struct {
    uint32_t seq;
    int16_t  samples[kFrameSamples];
} AudioSlot;

// Lock-free SPSC ring populated by AUHAL IOProc, drained by sender thread
static AudioSlot gRing[kRingSlots];
static _Atomic uint32_t gRingWrite = 0;
static _Atomic uint32_t gRingRead = 0;
static _Atomic uint32_t gAudioSeq = 0;
static _Atomic uint64_t gPacketsSent = 0;
static _Atomic uint64_t gPacketsDropped = 0;
static int gWakePipe[2] = { -1, -1 };

// Accumulator used strictly on the single AUHAL real-time thread
static int16_t gAccum[kFrameSamples];
static uint32_t gAccumPos = 0;
static int16_t gRenderScratch[4096];

// Lock-free AUHAL session stats (reset on start, logged on stop)
static _Atomic uint64_t gSessionFrames = 0;
static _Atomic uint64_t gSessionNonZeroFrames = 0;
static _Atomic int32_t gSessionPeak = 0;

// Server, audio, and pendant state (protected by gStateLock)
static pthread_mutex_t gStateLock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic bool gRunning = true;
static bool gShuttingDown = false;
static bool gNoTccPrompt = false;
static bool gNoRfcomm = false;
static bool gTccRequestedOnce = false;
static int gListenFd = -1;
static int gClientFd = -1;
static uint64_t gClientGen = 0;
static char gClientPeer[64] = "";
static bool gClientVbcableReady = false;
static bool gClientCaptureActive = false; // Typeless only, never inferred from audio demand
static bool gClientOtherCapture = false;
static bool gMacCancelOnOpen = false;
static _Atomic uint64_t gIgnoredStopReplies = 0;
static uint64_t gBlockedStarts = 0;
static bool gClientRequestedCapture = false;
static bool gPendantCaptureOwned = false;
static bool gStreaming = false;
static bool gCaptureStartDeferred = false;
static uint64_t gCaptureDeferredGen = 0;
static _Atomic uint32_t gLastSoundcoreRunningState = 0;
static _Atomic uint64_t gLastSoundcoreAudioStoppedAtMs = 0;
static uint64_t gLastAuhalStoppedAtMs = 0;
static uint64_t gLastTypelessStoppedAtMs = 0;
static uint64_t gScoDeadzoneGuards = 0;
static bool gPrewarmActive = false;
static uint64_t gPrewarmGen = 0;
static AudioUnit gAudioUnit = NULL;
static AudioDeviceID gActiveDeviceId = kAudioObjectUnknown;
static AudioDeviceID gCachedSoundcoreDev = kAudioObjectUnknown;
static AudioDeviceID gRunningListenerDev = kAudioObjectUnknown; // Owned exclusively by gAudioDevQueue
static char gCachedSoundcoreUid[128] = "";
static char gMacDefaultInputName[256] = "";
static char gMacDefaultOutputName[256] = "";
static bool gAirpodsTscoGuardActive = false;
static uint64_t gLastDeviceScanMs = 0;
static char gLastStatusJson[4096] = "";
static char gTokenHex[128] = "";
static char gStatusPath[512] = "";
static char gSynergyLogPath[512] = "";
static uint16_t gListenPort = kDefaultPort;

// Cached authorization state (refreshed outside gStateLock on startup, callbacks, and every 30s)
static _Atomic long gCachedMicAuth = (long)AVAuthorizationStatusNotDetermined;
static _Atomic long gCachedBtAuth = (long)CBManagerAuthorizationNotDetermined;
static _Atomic bool gCachedAxTrusted = false;
static _Atomic uint64_t gLastAuthRefreshMs = 0;

// Serial queues for non-blocking TCP sends, CoreAudio device ops, and deferred capture timers
static dispatch_queue_t gNetSendQueue = NULL;
static int gActiveSendFd = -1;         // Owned exclusively by gNetSendQueue
static uint64_t gActiveSendGen = 0;    // Owned exclusively by gNetSendQueue
static dispatch_queue_t gCaptureQueue = NULL;
static dispatch_queue_t gAudioDevQueue = NULL;

// Atomic Synergy cursor state (driven by kqueue VNODE watcher on synergy.jsonl; O(1) read in event tap)
static _Atomic int gCursorOnPC = 0;            // 1 = Windows PC, 0 = Mac
static _Atomic bool gKeyboardTapActive = false;

// Compositor Cursor Hide state (main-thread-owned except atomics)
static _Atomic bool gCursorShieldReady = false;
static _Atomic int gSynergyCoreAlive = 0;
static _Atomic bool gCursorSessionActiveAtomic = false;
static NSCursor *gTransparentCursor = nil;
static int gCursorHideCount = 0;
static dispatch_source_t gCursorTimer = nil;
static bool gRemoteCursorSessionActive = false;
static int gCursorRehideLogCount = 0;
static id gGlobalMouseMonitor = nil;

// Pendant double-tap & keepalive state (protected by gStateLock / atomics)
static bool gRfcommConnected = false;
static bool gPendantSystemSleeping = false;
static bool gPendantHbWindowActive = false;
static bool gPendantFirstHbAcked = false;
static bool gExternalAudioActive = false;
static _Atomic uint64_t gPendantHbAcks = 0;
static _Atomic uint64_t gPendantIdleChecks = 0;
static _Atomic int64_t gPendantLastReplyUnix = 0;
static char gPendantFirmware[32] = "";
static int gPendantMode = -1;
static int gPendantMicOn = -1;
static int gPendantBattery = -1;
static int gPendantCaseBattery = -1;
static char gPendantColor[16] = "";
static uint64_t gRfcommReopens = 0;
static char gLastRfcommReopenReason[32] = "none";
static uint32_t gRfcommOpenFailures = 0;
static bool gRfcommContention = false;
static bool gObservedTypelessRunning = false;
static uint64_t gPcStartPendingUntil = 0;
static uint64_t gPcStopGraceUntil = 0;
static uint64_t gMacStartPendingUntil = 0;
static uint64_t gMacStopGraceUntil = 0;
static bool gMacStartDeferred = false;
static uint64_t gMacStartDeferredGen = 0;
static bool gPendingPendantStopSync = false;
static bool gNeedMacStopSync = false;
static uint64_t gMacStopSyncArmedAtMs = 0;
static uint64_t gDoubleTapCount = 0;
static char gLastDoubleTapRoute[16] = "none";
static _Atomic bool gPendingSigUsr1Reopen = false;
static _Atomic bool gPendingSigUsr2Rearm = false;   // SIGUSR2: manual full Bluetooth link re-arm

// Pendant link-health telemetry (protected by gStateLock).
// Background (a previous build): a mid-call disconnect removed HFP/AVRCP while the bridge's
// RFCOMM channel kept the ACL alive for 2h21m. After HFP was re-added on that same never-dropped ACL the pendant
// answered heartbeats/getDeviceInfo normally but never emitted another double-tap frame. Only a full ACL
// drop (or power cycle) resets the pendant's link state, so the bridge now enforces one.
static uint64_t gTapsThisLink = 0;
static int64_t gLastTapUnix = 0;        // wall-clock seconds; 0 = none (absolute so status.json only changes on events)
static int64_t gLinkSeenSinceUnix = 0;  // wall-clock seconds the current pendant ACL was first seen up; 0 = down/unknown
static bool gHfpLostOnLiveAcl = false;
static uint64_t gHardReestablishes = 0;
static char gLastHardReestablishReason[48] = "none";

// One-shot stopDictation echo suppression (main run loop / RFCOMM delegate only)
static uint64_t gSharedStartSent;
static bool consumeStartReply(uint8_t val,uint64_t now) {
    if (!gSharedStartSent || val>2) return false;
    uint64_t sent=gSharedStartSent;
    gSharedStartSent=0;
    return val==1 && now>=sent && now-sent<=1000;
}
static bool gPendingStopEcho = false;
static uint64_t gPendingStopEchoArmedAtMs = 0;
// Observed ACKs up to 1073 ms on a loaded host. A real nonzero start supersedes
// the previous STOP, so a rapid 01 -> 00 start/stop pair is never debounced.
enum { kStopReplyWindowMs = 1500 };
static bool consumeStopReply(uint8_t val, uint64_t now) {
    if (!gPendingStopEcho) return false;
    if (val > 2) return false;
    gPendingStopEcho = false;
    return val == 0 && now >= gPendingStopEchoArmedAtMs &&
           now - gPendingStopEchoArmedAtMs <= kStopReplyWindowMs;
}

static void logMsg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void logMsg(const char *fmt, ...) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tm_now;
    localtime_r(&tv.tv_sec, &tm_now);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tm_now);
    fprintf(stderr, "%s.%03d [soundcore-bridge] ", ts, (int)(tv.tv_usec / 1000));
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fprintf(stderr, "\n");
    fflush(stderr);
}

static inline uint64_t nowMs(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ULL;
}

static inline uint64_t elapsedMs(uint64_t now, uint64_t start) {
    return (now > start) ? (now - start) : 0ULL;
}

static void refreshCachedAuthStatus(void) {
    AVAuthorizationStatus mic = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    CBManagerAuthorization bt = CBManager.authorization;
    bool ax = AXIsProcessTrusted();
    atomic_store_explicit(&gCachedMicAuth, (long)mic, memory_order_release);
    atomic_store_explicit(&gCachedBtAuth, (long)bt, memory_order_release);
    atomic_store_explicit(&gCachedAxTrusted, ax, memory_order_release);
    atomic_store_explicit(&gLastAuthRefreshMs, nowMs(), memory_order_release);
}

static bool constantTimeEq(const char *a, const char *b, size_t n) {
    unsigned char diff = 0;
    for (size_t i = 0; i < n; i++) {
        diff |= (unsigned char)a[i] ^ (unsigned char)b[i];
    }
    return diff == 0;
}

static const char *statusName(uint8_t st) {
    switch (st) {
        case STATUS_READY: return "ready";
        case STATUS_DEVICE_OFFLINE: return "device_offline";
        case STATUS_MIC_PERMISSION_REQUIRED: return "mic_permission_required";
        case STATUS_STREAMING: return "streaming";
        default: return "error";
    }
}

static inline bool isPcBusyLocked(uint64_t now) {
    return gClientCaptureActive || (now < gPcStartPendingUntil);
}

static inline bool isMacBusyLocked(uint64_t now, bool typelessRunning) {
    return typelessRunning || (now < gMacStartPendingUntil) || gMacStartDeferred;
}

static void clearPendantMetadataLocked(void) {
    gPendantFirmware[0] = '\0';
    gPendantMode = -1;
    gPendantMicOn = -1;
    gPendantBattery = -1;
    gPendantCaseBattery = -1;
    gPendantColor[0] = '\0';
}

static const char *derivedActiveDictationTargetLocked(uint64_t now) {
    if (isPcBusyLocked(now)) return "pc";
    if (isMacBusyLocked(now, gObservedTypelessRunning)) return "mac";
    return "none";
}

static void updateSoundcoreRunningListenerAsync(AudioDeviceID newDev);

static void writeStatusFileLocked(void);
static void setCursorOnPCState(int nextState, const char *reason);
static void syncRemoteCursorOnMain(const char *reason);
static void restoreLocalCursorOnMain(const char *reason);

// ============================================================================
// Async kqueue VNODE Synergy Log Watcher (maintains atomic gCursorOnPC)
// ============================================================================

static os_unfair_lock gSynergyLogLock = OS_UNFAIR_LOCK_INIT;
static int gSynergyLogFd = -1;
static ino_t gSynergyLogIno = 0;
static off_t gSynergyLogOff = 0;
static NSMutableData *gSynergyLogPartial = nil;
static _Atomic int gSynergyReplaying = 1;
static dispatch_queue_t gSynergyLogQ = NULL;
static dispatch_source_t gSynergyLogVnode = NULL;

static inline bool isCursorOnPC(void) {
    return atomic_load_explicit(&gCursorOnPC, memory_order_acquire) != 0;
}

static inline bool lineHasNeedle(const char *line, size_t len, const char *needle) {
    return memmem(line, len, needle, strlen(needle)) != NULL;
}

static bool matchSynergyScreenLine(const char *line, size_t len, int *stateOut, const char **reasonOut) {
    if (lineHasNeedle(line, len, "\"msg\":\"leaving screen\"")) {
        if (stateOut) *stateOut = 1;
        if (reasonOut) *reasonOut = "leaving screen";
        return true;
    }
    if (lineHasNeedle(line, len, "\"msg\":\"entering screen\"")) {
        if (stateOut) *stateOut = 0;
        if (reasonOut) *reasonOut = "entering screen";
        return true;
    }
    if (lineHasNeedle(line, len, "\"msg\":\"starting core\"")) {
        if (stateOut) *stateOut = 0;
        if (reasonOut) *reasonOut = "starting core";
        return true;
    }
    if (lineHasNeedle(line, len, "\"msg\":\"core process exited")) {
        if (stateOut) *stateOut = 0;
        if (reasonOut) *reasonOut = "core process exited";
        return true;
    }
    if (lineHasNeedle(line, len, "\"msg\":\"stopping core\"") ||
        lineHasNeedle(line, len, "stopping core")) {
        if (stateOut) *stateOut = 0;
        if (reasonOut) *reasonOut = "stopping core";
        return true;
    }
    if (lineHasNeedle(line, len, "\"msg\":\"core connection state: Listening\"")) {
        if (stateOut) *stateOut = 0;
        if (reasonOut) *reasonOut = "core connection state: Listening";
        return true;
    }
    if (lineHasNeedle(line, len, "\"msg\":\"core connection state: Disconnected\"")) {
        if (stateOut) *stateOut = 0;
        if (reasonOut) *reasonOut = "core connection state: Disconnected";
        return true;
    }
    if (lineHasNeedle(line, len, "has disconnected")) {
        if (stateOut) *stateOut = 0;
        if (reasonOut) *reasonOut = "has disconnected";
        return true;
    }
    return false;
}

static void applySynergyScreenLine(const char *line, size_t len, bool *matchedAny) {
    int nextState = 0;
    const char *reason = NULL;
    if (!matchSynergyScreenLine(line, len, &nextState, &reason)) return;
    if (matchedAny) *matchedAny = true;

    setCursorOnPCState(nextState, reason ? reason : "log");
}

// Scans a file tail (up to 512 KB) including any final line without a trailing newline.
static bool scanRotatedSynergyLogFile(const char *path, int *stateOut) {
    if (!path || path[0] == '\0') return false;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    off_t end = lseek(fd, 0, SEEK_END);
    if (end <= 0) { close(fd); return false; }
    static const size_t kCap = 524288;
    char *buf = (char *)malloc(kCap);
    if (!buf) { close(fd); return false; }
    off_t start = end > (off_t)kCap ? end - (off_t)kCap : 0;
    ssize_t n = pread(fd, buf, kCap, start);
    close(fd);
    if (n <= 0) { free(buf); return false; }

    bool found = false;
    int lastState = 0;
    size_t lineStart = 0;
    for (size_t i = 0; i <= (size_t)n; i++) {
        if (i == (size_t)n || buf[i] == '\n') {
            if (i > lineStart) {
                int st = 0;
                if (matchSynergyScreenLine(buf + lineStart, i - lineStart, &st, NULL)) {
                    found = true;
                    lastState = st;
                }
            }
            lineStart = i + 1;
        }
    }
    free(buf);
    if (found && stateOut) *stateOut = lastState;
    return found;
}

static void refreshSynergyLogState(void);

static void armSynergyVnodeLocked(void) {
    if (gSynergyLogVnode) {
        dispatch_source_cancel(gSynergyLogVnode);
        gSynergyLogVnode = NULL;
    }
    if (gSynergyLogFd < 0 || !gSynergyLogQ) return;
    int watchFd = dup(gSynergyLogFd);
    if (watchFd < 0) return;
    fcntl(watchFd, F_SETFD, FD_CLOEXEC);
    dispatch_source_t src = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)watchFd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_EXTEND | DISPATCH_VNODE_DELETE |
        DISPATCH_VNODE_RENAME | DISPATCH_VNODE_REVOKE,
        gSynergyLogQ);
    dispatch_source_set_event_handler(src, ^{
        refreshSynergyLogState();
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(watchFd);
    });
    gSynergyLogVnode = src;
    dispatch_resume(src);
}

static void refreshSynergyLogState(void) {
    if (gSynergyLogPath[0] == '\0') return;
    os_unfair_lock_lock(&gSynergyLogLock);
    struct stat st;
    if (stat(gSynergyLogPath, &st) != 0) {
        if (gSynergyLogVnode) {
            dispatch_source_cancel(gSynergyLogVnode);
            gSynergyLogVnode = NULL;
        }
        if (gSynergyLogFd >= 0) {
            close(gSynergyLogFd);
            gSynergyLogFd = -1;
        }
        os_unfair_lock_unlock(&gSynergyLogLock);
        return;
    }

    bool firstAttach = (gSynergyLogFd < 0 && gSynergyLogIno == 0);
    bool reopen = (gSynergyLogFd < 0 || st.st_ino != gSynergyLogIno || st.st_size < gSynergyLogOff);
    if (reopen) {
        if (gSynergyLogFd >= 0) {
            close(gSynergyLogFd);
            gSynergyLogFd = -1;
        }
        gSynergyLogFd = open(gSynergyLogPath, O_RDONLY | O_CLOEXEC);
        gSynergyLogIno = st.st_ino;
        static const off_t kInitialTailBytes = 524288;
        gSynergyLogOff = (firstAttach && st.st_size > kInitialTailBytes)
                             ? (st.st_size - kInitialTailBytes)
                             : 0;
        gSynergyLogPartial = [NSMutableData data];
        if (gSynergyLogFd < 0) {
            os_unfair_lock_unlock(&gSynergyLogLock);
            return;
        }
        armSynergyVnodeLocked();
    }

    bool matchedAny = false;
    char buf[65536];
    for (;;) {
        ssize_t n = pread(gSynergyLogFd, buf, sizeof(buf), gSynergyLogOff);
        if (n <= 0) break;
        gSynergyLogOff += n;
        [gSynergyLogPartial appendBytes:buf length:(NSUInteger)n];
        const char *p = (const char *)gSynergyLogPartial.bytes;
        size_t len = gSynergyLogPartial.length;
        size_t start = 0;
        for (size_t i = 0; i < len; i++) {
            if (p[i] == '\n') {
                applySynergyScreenLine(p + start, i - start, &matchedAny);
                start = i + 1;
            }
        }
        if (start > 0) {
            [gSynergyLogPartial replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
        }
        if (gSynergyLogPartial.length > (1u << 20)) {
            gSynergyLogPartial.length = 0;
        }
    }

    // Handle final-line-without-newline edge case without discarding partial buffer:
    // if EOF currently holds a complete JSON line lacking '\n', apply it idempotently.
    if (gSynergyLogPartial.length > 0) {
        const char *p = (const char *)gSynergyLogPartial.bytes;
        size_t rem = gSynergyLogPartial.length;
        while (rem > 0 && (p[rem - 1] == '\r' || p[rem - 1] == ' ' || p[rem - 1] == '\t')) rem--;
        if (rem > 0 && p[rem - 1] == '}') {
            applySynergyScreenLine(p, rem, &matchedAny);
        }
    }

    // On initial attach, if the current file had no screen-state record yet (freshly rotated),
    // inspect synergy.jsonl.1 so we recover the true screen state.
    if (firstAttach && !matchedAny) {
        char rotatedPath[528];
        snprintf(rotatedPath, sizeof(rotatedPath), "%s.1", gSynergyLogPath);
        int rotState = 0;
        if (scanRotatedSynergyLogFile(rotatedPath, &rotState)) {
            atomic_store_explicit(&gCursorOnPC, rotState, memory_order_release);
        }
    }

    os_unfair_lock_unlock(&gSynergyLogLock);
}

static void startSynergyLogWatcher(void) {
    if (gSynergyLogQ) return;
    gSynergyLogQ = dispatch_queue_create("local.soundcore-mic-bridge.synergylog", DISPATCH_QUEUE_SERIAL);
    atomic_store_explicit(&gSynergyReplaying, 1, memory_order_release);
    dispatch_sync(gSynergyLogQ, ^{
        refreshSynergyLogState();
    });
    atomic_store_explicit(&gSynergyReplaying, 0, memory_order_release);
    logMsg("Synergy kqueue VNODE watcher active (%s; initial cursor_on_pc=%d)",
           gSynergyLogPath, isCursorOnPC() ? 1 : 0);
}

static void stopSynergyLogWatcher(void) {
    if (!gSynergyLogQ) return;
    dispatch_sync(gSynergyLogQ, ^{
        os_unfair_lock_lock(&gSynergyLogLock);
        if (gSynergyLogVnode) {
            dispatch_source_cancel(gSynergyLogVnode);
            gSynergyLogVnode = NULL;
        }
        if (gSynergyLogFd >= 0) {
            close(gSynergyLogFd);
            gSynergyLogFd = -1;
        }
        gSynergyLogPartial = nil;
        os_unfair_lock_unlock(&gSynergyLogLock);
    });
}

// ============================================================================
// Compositor Cursor Hide (Synergy PC-Active Cursor Shield)
// ============================================================================

static bool isSynergyCoreRunning(void) {
    int byteCount = proc_listpids(PROC_ALL_PIDS, 0, NULL, 0);
    if (byteCount <= 0) return false;
    int cap = (byteCount / (int)sizeof(pid_t)) + 64;
    pid_t *pids = (pid_t *)calloc((size_t)cap, sizeof(pid_t));
    if (!pids) return false;
    int actualBytes = proc_listpids(PROC_ALL_PIDS, 0, pids, cap * (int)sizeof(pid_t));
    int count = actualBytes > 0 ? actualBytes / (int)sizeof(pid_t) : 0;
    bool found = false;
    char name[64];
    for (int i = 0; i < count; i++) {
        if (pids[i] <= 0) continue;
        name[0] = '\0';
        if (proc_name(pids[i], name, sizeof(name)) > 0) {
            if (strcmp(name, "synergy-core") == 0) {
                found = true;
                break;
            }
        }
    }
    free(pids);
    return found;
}

typedef int CGSConnectionID;
typedef CGSConnectionID (*CGSDefaultConnectionFn)(void);
typedef CGError (*CGSSetConnectionPropertyFn)(CGSConnectionID cid,
                                              CGSConnectionID targetCID,
                                              CFStringRef key,
                                              CFTypeRef value);

static bool cursorIsVisible(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return CGCursorIsVisible() != 0;
#pragma clang diagnostic pop
}

static void setupTransparentCursorOnMain(void) {
    if (gTransparentCursor) return;
    NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(1.0, 1.0)];
    [img lockFocus];
    [[NSColor clearColor] setFill];
    NSRectFill(NSMakeRect(0.0, 0.0, 1.0, 1.0));
    [img unlockFocus];
    gTransparentCursor = [[NSCursor alloc] initWithImage:img hotSpot:NSZeroPoint];
}

static bool enableBackgroundCursorControlOnMain(void) {
    void *symDefault = dlsym(RTLD_DEFAULT, "_CGSDefaultConnection");
    void *symSetProp = dlsym(RTLD_DEFAULT, "CGSSetConnectionProperty");
    if (!symDefault || !symSetProp) {
        logMsg("Compositor cursor shield: SetsCursorInBackground=FAILED (dlsym _CGSDefaultConnection=%p CGSSetConnectionProperty=%p)",
               symDefault, symSetProp);
        atomic_store_explicit(&gCursorShieldReady, false, memory_order_release);
        return false;
    }

    CGSDefaultConnectionFn fnDefault = NULL;
    CGSSetConnectionPropertyFn fnSetProp = NULL;
    memcpy(&fnDefault, &symDefault, sizeof(fnDefault));
    memcpy(&fnSetProp, &symSetProp, sizeof(fnSetProp));

    CGSConnectionID cid = fnDefault();
    if (cid == 0) {
        logMsg("Compositor cursor shield: SetsCursorInBackground=FAILED (_CGSDefaultConnection returned 0)");
        atomic_store_explicit(&gCursorShieldReady, false, memory_order_release);
        return false;
    }

    CGError err = fnSetProp(cid, cid, CFSTR("SetsCursorInBackground"), kCFBooleanTrue);
    bool ok = (err == kCGErrorSuccess);
    bool ready = ok && (gTransparentCursor != nil);
    atomic_store_explicit(&gCursorShieldReady, ready, memory_order_release);
    logMsg("Compositor cursor shield: SetsCursorInBackground=%s (cid=%d err=%d cursorVisible=%d)",
           ok ? "OK" : "FAILED", cid, (int)err, cursorIsVisible() ? 1 : 0);
    return ready;
}

static void stopCursorTimerOnMain(void) {
    if (gCursorTimer) {
        dispatch_source_cancel(gCursorTimer);
        gCursorTimer = nil;
    }
}

static void enforceRemoteCursorHiddenOnMain(void) {
    if (!isCursorOnPC()) {
        return;
    }
    if (gTransparentCursor) {
        [gTransparentCursor set];
    }
    bool visBefore = cursorIsVisible();
    if (visBefore || gCursorHideCount == 0) {
        static const int kMaxHideCount = 64;
        if (gCursorHideCount < kMaxHideCount) {
            CGError err = CGDisplayHideCursor(CGMainDisplayID());
            gCursorHideCount++;
            bool visAfter = cursorIsVisible();
            if (gCursorRehideLogCount < 5) {
                gCursorRehideLogCount++;
                logMsg("Cursor hide #%d (session re-hide %d/5): err=%d visBefore=%d visAfter=%d",
                       gCursorHideCount, gCursorRehideLogCount, (int)err,
                       visBefore ? 1 : 0, visAfter ? 1 : 0);
            }
        }
    }
}

static void restoreLocalCursorOnMain(const char *reason) {
    bool wasActive = gRemoteCursorSessionActive || (gCursorTimer != nil) || (gCursorHideCount > 0);
    stopCursorTimerOnMain();

    int released = 0;
    while (gCursorHideCount > 0) {
        CGDisplayShowCursor(CGMainDisplayID());
        gCursorHideCount--;
        released++;
    }

    int extraShows = 0;
    while (!cursorIsVisible() && extraShows < 4) {
        CGDisplayShowCursor(CGMainDisplayID());
        extraShows++;
    }

    [[NSCursor arrowCursor] set];
    CGError assocErr = CGAssociateMouseAndMouseCursorPosition(true);
    gRemoteCursorSessionActive = false;
    atomic_store_explicit(&gCursorSessionActiveAtomic, false, memory_order_release);
    gCursorRehideLogCount = 0;

    if (wasActive || released > 0 || extraShows > 0) {
        logMsg("Cursor restored (%s): released=%d extraShows=%d assocErr=%d visAfter=%d",
               reason ? reason : "local",
               released,
               extraShows,
               (int)assocErr,
               cursorIsVisible() ? 1 : 0);
    }
}

static void startCursorTimerOnMain(void) {
    if (gCursorTimer) return;
    dispatch_source_t timer = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC),
                              50 * NSEC_PER_MSEC,
                              10 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        if (!isCursorOnPC() ||
            atomic_load_explicit(&gSynergyCoreAlive, memory_order_acquire) == 0) {
            restoreLocalCursorOnMain("cursor timer saw local/stopped");
            return;
        }
        enforceRemoteCursorHiddenOnMain();
    });
    gCursorTimer = timer;
    dispatch_resume(timer);
}

static void syncRemoteCursorOnMain(const char *reason) {
    if (isCursorOnPC()) {
        bool coreAlive = isSynergyCoreRunning();
        atomic_store_explicit(&gSynergyCoreAlive, coreAlive ? 1 : 0, memory_order_release);
        if (!coreAlive) {
            int prev = atomic_exchange_explicit(&gCursorOnPC, 0, memory_order_acq_rel);
            if (prev != 0) {
                logMsg("Synergy cursor state -> Mac (synergy-core not running)");
                pthread_mutex_lock(&gStateLock);
                writeStatusFileLocked();
                pthread_mutex_unlock(&gStateLock);
            }
            if (gRemoteCursorSessionActive || gCursorTimer != nil || gCursorHideCount > 0) {
                restoreLocalCursorOnMain("synergy-core not running");
            }
            return;
        }
        if (!gRemoteCursorSessionActive) {
            gRemoteCursorSessionActive = true;
            atomic_store_explicit(&gCursorSessionActiveAtomic, true, memory_order_release);
            gCursorRehideLogCount = 0;
        }
        enforceRemoteCursorHiddenOnMain();
        startCursorTimerOnMain();
    } else if (gRemoteCursorSessionActive || gCursorTimer != nil || gCursorHideCount > 0) {
        restoreLocalCursorOnMain(reason ? reason : "local");
    }
}

static void setCursorOnPCState(int nextState, const char *reason) {
    int normalized = nextState ? 1 : 0;
    int prev = atomic_exchange_explicit(&gCursorOnPC, normalized, memory_order_acq_rel);
    if (atomic_load_explicit(&gSynergyReplaying, memory_order_acquire) != 0) {
        return;
    }
    const char *why = reason ? reason : "state change";
    if (prev != normalized) {
        dispatch_async(dispatch_get_main_queue(), ^{
            logMsg("Synergy cursor state -> %s (%s)", normalized ? "PC" : "Mac", why);
            pthread_mutex_lock(&gStateLock);
            writeStatusFileLocked();
            pthread_mutex_unlock(&gStateLock);
            syncRemoteCursorOnMain(why);
        });
    } else if (normalized == 0 &&
               atomic_load_explicit(&gCursorSessionActiveAtomic, memory_order_acquire)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!isCursorOnPC() &&
                (gRemoteCursorSessionActive || gCursorTimer != nil || gCursorHideCount > 0)) {
                restoreLocalCursorOnMain(why);
            }
        });
    }
}

static AudioDeviceID findSoundcoreInputDevice(char *uidOut, size_t uidCap) {
    if (uidOut && uidCap > 0) uidOut[0] = '\0';
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) != noErr || size == 0) {
        return kAudioObjectUnknown;
    }
    UInt32 count = size / sizeof(AudioDeviceID);
    AudioDeviceID *devs = (AudioDeviceID *)malloc(size);
    if (!devs) return kAudioObjectUnknown;

    AudioDeviceID found = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, devs) == noErr) {
        for (UInt32 i = 0; i < count; i++) {
            AudioObjectPropertyAddress sAddr = {
                kAudioDevicePropertyStreams,
                kAudioObjectPropertyScopeInput,
                kAudioObjectPropertyElementMain
            };
            UInt32 sSize = 0;
            if (AudioObjectGetPropertyDataSize(devs[i], &sAddr, 0, NULL, &sSize) != noErr || sSize == 0) {
                continue;
            }
            CFStringRef name = NULL;
            UInt32 nSize = sizeof(name);
            AudioObjectPropertyAddress nAddr = {
                kAudioObjectPropertyName,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            bool match = false;
            if (AudioObjectGetPropertyData(devs[i], &nAddr, 0, NULL, &nSize, &name) == noErr && name) {
                match = CFEqual(name, CFSTR("soundcore Work"));
                CFRelease(name);
            }
            CFStringRef uid = NULL;
            UInt32 uSize = sizeof(uid);
            AudioObjectPropertyAddress uAddr = {
                kAudioDevicePropertyDeviceUID,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            if (AudioObjectGetPropertyData(devs[i], &uAddr, 0, NULL, &uSize, &uid) == noErr && uid) {
                if (!match && CFStringFind(uid, CFSTR("PENDANT-ADDRESS"), kCFCompareCaseInsensitive).location != kCFNotFound) {
                    match = true;
                }
            }
            if (match) {
                UInt32 alive = 1;
                UInt32 aSize = sizeof(alive);
                AudioObjectPropertyAddress aAddr = {
                    kAudioDevicePropertyDeviceIsAlive,
                    kAudioObjectPropertyScopeGlobal,
                    kAudioObjectPropertyElementMain
                };
                if (AudioObjectGetPropertyData(devs[i], &aAddr, 0, NULL, &aSize, &alive) == noErr && alive == 0) {
                    if (uid) CFRelease(uid);
                    continue;
                }
                found = devs[i];
                if (uidOut && uidCap > 0 && uid) {
                    CFStringGetCString(uid, uidOut, (CFIndex)uidCap, kCFStringEncodingUTF8);
                }
                if (uid) CFRelease(uid);
                break;
            }
            if (uid) CFRelease(uid);
        }
    }
    free(devs);
    return found;
}

// ============================================================================
// Optional Mac Default Input Enforcer, AirPods btfo=1 (tsco) Guard,
// & Soundcore HFP Output Auto-Revert Guard
// (Only ever modifies Default Output to revert away from soundcore Work HFP!)
// ============================================================================

@interface DefaultOutputDeviceInfo : NSObject
@property (nonatomic, assign) AudioDeviceID dev;
@property (nonatomic, copy)   NSString *uid;
@property (nonatomic, copy)   NSString *name;
@property (nonatomic, assign) UInt32 transportType;
@end

@implementation DefaultOutputDeviceInfo
@end

static bool getAudioDeviceName(AudioDeviceID dev, char *out, size_t cap) {
    if (!out || cap == 0) return false;
    out[0] = '\0';
    if (dev == kAudioObjectUnknown) return false;
    CFStringRef name = NULL;
    UInt32 sz = sizeof(name);
    AudioObjectPropertyAddress addr = {
        kAudioObjectPropertyName,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &sz, &name) == noErr && name) {
        Boolean ok = CFStringGetCString(name, out, (CFIndex)cap, kCFStringEncodingUTF8);
        CFRelease(name);
        return ok ? true : false;
    }
    return false;
}

static UInt32 getAudioDeviceTransportType(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return 0;
    UInt32 transport = 0;
    UInt32 sz = sizeof(transport);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyTransportType,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &sz, &transport) != noErr) {
        return 0;
    }
    return transport;
}

static bool isBluetoothTransport(UInt32 t) {
    return t == kAudioDeviceTransportTypeBluetooth ||
           t == kAudioDeviceTransportTypeBluetoothLE;
}

static bool isSoundcoreUidString(NSString *uid) {
    if (!uid || uid.length == 0) return false;
    return [uid rangeOfString:@"PENDANT-ADDRESS:"
                      options:(NSCaseInsensitiveSearch | NSAnchoredSearch)].location != NSNotFound ||
           [uid caseInsensitiveCompare:@"PENDANT-ADDRESS"] == NSOrderedSame;
}

static DefaultOutputDeviceInfo *getDefaultOutputDeviceInfo(void) {
    DefaultOutputDeviceInfo *info = [DefaultOutputDeviceInfo new];
    info.dev = kAudioObjectUnknown;
    info.uid = @"";
    info.name = @"";
    info.transportType = 0;

    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 sz = sizeof(dev);
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, &dev) != noErr ||
        dev == kAudioObjectUnknown) {
        return info;
    }

    info.dev = dev;

    CFStringRef cfUid = NULL;
    UInt32 uSz = sizeof(cfUid);
    AudioObjectPropertyAddress uAddr = {
        kAudioDevicePropertyDeviceUID,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev, &uAddr, 0, NULL, &uSz, &cfUid) == noErr && cfUid) {
        info.uid = CFBridgingRelease(cfUid);
    }

    CFStringRef cfName = NULL;
    UInt32 nSz = sizeof(cfName);
    AudioObjectPropertyAddress nAddr = {
        kAudioObjectPropertyName,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev, &nAddr, 0, NULL, &nSz, &cfName) == noErr && cfName) {
        info.name = CFBridgingRelease(cfName);
    }

    info.transportType = getAudioDeviceTransportType(dev);
    return info;
}

static bool isOtherBluetoothOutputDefault(DefaultOutputDeviceInfo *outInfo) {
    if (!outInfo || outInfo.dev == kAudioObjectUnknown) return false;
    if (!isBluetoothTransport(outInfo.transportType)) return false;
    if (isSoundcoreUidString(outInfo.uid)) return false;
    return true;
}

static AudioDeviceID getDefaultInputDevice(void) {
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 sz = sizeof(dev);
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, &dev) != noErr) {
        return kAudioObjectUnknown;
    }
    return dev;
}

static bool setDefaultInputDevice(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return false;
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    OSStatus err = AudioObjectSetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, sizeof(dev), &dev);
    if (err != noErr) {
        logMsg("WARNING: AudioObjectSetPropertyData(DefaultInput=%u) failed: %d", (unsigned)dev, (int)err);
        return false;
    }
    return true;
}

static bool isAudioDeviceAlive(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return false;
    UInt32 alive = 1;
    UInt32 sz = sizeof(alive);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceIsAlive,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (!AudioObjectHasProperty(dev, &addr)) return true;
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &sz, &alive) != noErr) {
        return false;
    }
    return alive != 0;
}

static bool setDefaultOutputDevice(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return false;
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    OSStatus err = AudioObjectSetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, sizeof(dev), &dev);
    if (err != noErr) {
        logMsg("WARNING: AudioObjectSetPropertyData(DefaultOutput=%u) failed: %d", (unsigned)dev, (int)err);
        return false;
    }
    return true;
}

static AudioDeviceID findNormalOutputDevice(const char *preferredUid) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) != noErr || size == 0) {
        return kAudioObjectUnknown;
    }
    UInt32 count = size / sizeof(AudioDeviceID);
    AudioDeviceID *devs = (AudioDeviceID *)malloc(size);
    if (!devs) return kAudioObjectUnknown;

    AudioDeviceID preferredMatch = kAudioObjectUnknown;
    AudioDeviceID builtInExact = kAudioObjectUnknown;
    AudioDeviceID builtInFallback = kAudioObjectUnknown;
    bool havePreferred = (preferredUid && preferredUid[0] != '\0');

    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, devs) == noErr) {
        for (UInt32 i = 0; i < count; i++) {
            AudioObjectPropertyAddress sAddr = {
                kAudioDevicePropertyStreams,
                kAudioObjectPropertyScopeOutput,
                kAudioObjectPropertyElementMain
            };
            UInt32 sSize = 0;
            if (AudioObjectGetPropertyDataSize(devs[i], &sAddr, 0, NULL, &sSize) != noErr || sSize == 0) {
                continue;
            }
            if (!isAudioDeviceAlive(devs[i])) {
                continue;
            }
            CFStringRef cfUid = NULL;
            UInt32 uSize = sizeof(cfUid);
            AudioObjectPropertyAddress uAddr = {
                kAudioDevicePropertyDeviceUID,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            NSString *uidStr = nil;
            if (AudioObjectGetPropertyData(devs[i], &uAddr, 0, NULL, &uSize, &cfUid) == noErr && cfUid) {
                uidStr = CFBridgingRelease(cfUid);
            }
            if (isSoundcoreUidString(uidStr)) {
                continue; // NEVER switch Default Output onto soundcore Work
            }
            char nm[128] = "";
            bool hasName = getAudioDeviceName(devs[i], nm, sizeof(nm));
            if (hasName && strcasecmp(nm, "soundcore Work") == 0) {
                continue;
            }
            if (havePreferred && uidStr && uidStr.length > 0 &&
                strcmp(uidStr.UTF8String, preferredUid) == 0) {
                preferredMatch = devs[i];
                break;
            }
            if (builtInExact == kAudioObjectUnknown && uidStr &&
                [uidStr isEqualToString:@"BuiltInSpeakerDevice"]) {
                builtInExact = devs[i];
            }
            if (builtInFallback == kAudioObjectUnknown) {
                if (getAudioDeviceTransportType(devs[i]) == kAudioDeviceTransportTypeBuiltIn) {
                    builtInFallback = devs[i];
                } else if (hasName && strstr(nm, "MacBook Pro Speakers") != NULL) {
                    builtInFallback = devs[i];
                }
            }
        }
    }
    free(devs);
    if (preferredMatch != kAudioObjectUnknown) return preferredMatch;
    if (builtInExact != kAudioObjectUnknown) return builtInExact;
    return builtInFallback;
}

static AudioDeviceID findBuiltInMicDevice(void) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) != noErr || size == 0) {
        return kAudioObjectUnknown;
    }
    UInt32 count = size / sizeof(AudioDeviceID);
    AudioDeviceID *devs = (AudioDeviceID *)malloc(size);
    if (!devs) return kAudioObjectUnknown;

    AudioDeviceID exactMatch = kAudioObjectUnknown;
    AudioDeviceID builtInFallback = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, devs) == noErr) {
        for (UInt32 i = 0; i < count; i++) {
            AudioObjectPropertyAddress sAddr = {
                kAudioDevicePropertyStreams,
                kAudioObjectPropertyScopeInput,
                kAudioObjectPropertyElementMain
            };
            UInt32 sSize = 0;
            if (AudioObjectGetPropertyDataSize(devs[i], &sAddr, 0, NULL, &sSize) != noErr || sSize == 0) {
                continue;
            }
            UInt32 alive = 1;
            UInt32 aSize = sizeof(alive);
            AudioObjectPropertyAddress aAddr = {
                kAudioDevicePropertyDeviceIsAlive,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            if (AudioObjectGetPropertyData(devs[i], &aAddr, 0, NULL, &aSize, &alive) == noErr && alive == 0) {
                continue;
            }
            CFStringRef uid = NULL;
            UInt32 uSize = sizeof(uid);
            AudioObjectPropertyAddress uAddr = {
                kAudioDevicePropertyDeviceUID,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            if (AudioObjectGetPropertyData(devs[i], &uAddr, 0, NULL, &uSize, &uid) == noErr && uid) {
                bool isExact = CFEqual(uid, CFSTR("BuiltInMicrophoneDevice"));
                CFRelease(uid);
                if (isExact) {
                    exactMatch = devs[i];
                    break;
                }
            }
            if (builtInFallback == kAudioObjectUnknown) {
                if (getAudioDeviceTransportType(devs[i]) == kAudioDeviceTransportTypeBuiltIn) {
                    builtInFallback = devs[i];
                } else {
                    char nm[128] = "";
                    if (getAudioDeviceName(devs[i], nm, sizeof(nm)) &&
                        strstr(nm, "MacBook Pro Microphone") != NULL) {
                        builtInFallback = devs[i];
                    }
                }
            }
        }
    }
    free(devs);
    return (exactMatch != kAudioObjectUnknown) ? exactMatch : builtInFallback;
}

static void ensureInputVolumeUnmuted(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return;
    static const AudioObjectPropertyElement elems[2] = { kAudioObjectPropertyElementMain, 1 };
    for (int i = 0; i < 2; i++) {
        AudioObjectPropertyAddress mAddr = {
            kAudioDevicePropertyMute,
            kAudioDevicePropertyScopeInput,
            elems[i]
        };
        if (AudioObjectHasProperty(dev, &mAddr)) {
            UInt32 muted = 0;
            UInt32 sz = sizeof(muted);
            Boolean settable = false;
            if (AudioObjectGetPropertyData(dev, &mAddr, 0, NULL, &sz, &muted) == noErr &&
                muted != 0 &&
                AudioObjectIsPropertySettable(dev, &mAddr, &settable) == noErr && settable) {
                UInt32 unmute = 0;
                if (AudioObjectSetPropertyData(dev, &mAddr, 0, NULL, sizeof(unmute), &unmute) == noErr) {
                    logMsg("Unmuted soundcore Work input (dev=%u elem=%u)", (unsigned)dev, (unsigned)elems[i]);
                }
            }
        }
        AudioObjectPropertyAddress vAddr = {
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyScopeInput,
            elems[i]
        };
        if (AudioObjectHasProperty(dev, &vAddr)) {
            Float32 vol = 1.0f;
            UInt32 sz = sizeof(vol);
            Boolean settable = false;
            if (AudioObjectGetPropertyData(dev, &vAddr, 0, NULL, &sz, &vol) == noErr &&
                vol < 0.05f &&
                AudioObjectIsPropertySettable(dev, &vAddr, &settable) == noErr && settable) {
                Float32 full = 1.0f;
                if (AudioObjectSetPropertyData(dev, &vAddr, 0, NULL, sizeof(full), &full) == noErr) {
                    logMsg("Restored soundcore Work input volume %.2f -> 1.00 (dev=%u elem=%u)",
                           (double)vol, (unsigned)dev, (unsigned)elems[i]);
                }
            }
        }
    }
}

// Owned exclusively by gAudioDevQueue
static int gLastTscoGuardState = -1; // -1=uninitialized, 0=inactive, 1=active
static char gLastTscoGuardOutUid[128] = "";
static char gLastNormalOutputUid[128] = "";
static uint64_t gLastOutputRevertFailLogMs = 0;

// Optional automatic input routing (off by default). Always retain the output guard.
// Legacy automatic DefaultInput policy & Soundcore HFP DefaultOutput guard:
// - If macOS auto-switched Default Output onto soundcore Work HFP speaker
//   (PENDANT-ADDRESS:output), immediately reverts Default Output to the last alive
//   normal output (gLastNormalOutputUid) or BuiltInSpeakerDevice, then re-queries
//   Default Output before evaluating the AirPods btfo=1/tsco guard.
// - If Default Output is another Bluetooth device (e.g. another headset, NOT soundcore Work):
//   activates airpods_tsco_guard_active and enforces DefaultInput = BuiltInMicrophoneDevice
//   (MacBook Pro Microphone), rejecting BOTH soundcore Work and another headset so AVFAudio/
//   corespeechd can NEVER trigger ConfigureBluetoothDevice(BT_in, BT_out) -> btfo=1 (tsco).
// - Otherwise (e.g. MacBook Pro Speakers):
//   if soundcore Work is online, enforces DefaultInput = soundcore Work;
//   if soundcore Work is offline and DefaultInput is any Bluetooth device, switches to
//   BuiltInMicrophoneDevice so AirPods never steals Default Input.
static void enforceDefaultInputPolicy(const char *reason) {
    @autoreleasepool {
        const char *why = reason ? reason : "check";
        AudioDeviceID curIn = getDefaultInputDevice();
        char curName[256] = "";
        getAudioDeviceName(curIn, curName, sizeof(curName));

        DefaultOutputDeviceInfo *outInfo = getDefaultOutputDeviceInfo();
        bool outIsSoundcore = (outInfo.dev != kAudioObjectUnknown) &&
                              (isSoundcoreUidString(outInfo.uid) ||
                               (outInfo.name && [outInfo.name caseInsensitiveCompare:@"soundcore Work"] == NSOrderedSame));
        if (outIsSoundcore) {
            AudioDeviceID restoreDev = findNormalOutputDevice(gLastNormalOutputUid);
            if (restoreDev != kAudioObjectUnknown && restoreDev != outInfo.dev) {
                char restoreName[128] = "";
                getAudioDeviceName(restoreDev, restoreName, sizeof(restoreName));
                if (setDefaultOutputDevice(restoreDev)) {
                    logMsg("Soundcore output guard (%s): reverted DefaultOutput '%s' (dev=%u uid=%s) -> '%s' (dev=%u)",
                           why,
                           (outInfo.name && outInfo.name.length > 0) ? outInfo.name.UTF8String : "soundcore Work",
                           (unsigned)outInfo.dev,
                           (outInfo.uid && outInfo.uid.length > 0) ? outInfo.uid.UTF8String : "",
                           restoreName[0] ? restoreName : "(normal output)",
                           (unsigned)restoreDev);
                    outInfo = getDefaultOutputDeviceInfo();
                    outIsSoundcore = (outInfo.dev != kAudioObjectUnknown) &&
                                     (isSoundcoreUidString(outInfo.uid) ||
                                      (outInfo.name && [outInfo.name caseInsensitiveCompare:@"soundcore Work"] == NSOrderedSame));
                }
            } else {
                uint64_t now = nowMs();
                if (gLastOutputRevertFailLogMs == 0ULL || elapsedMs(now, gLastOutputRevertFailLogMs) >= 10000ULL) {
                    gLastOutputRevertFailLogMs = now;
                    logMsg("WARNING: Soundcore output guard (%s): DefaultOutput is '%s' (dev=%u) but no alive non-soundcore output device found",
                           why,
                           (outInfo.name && outInfo.name.length > 0) ? outInfo.name.UTF8String : "soundcore Work",
                           (unsigned)outInfo.dev);
                }
            }
        }
        if (!outIsSoundcore &&
            outInfo.dev != kAudioObjectUnknown &&
            outInfo.uid && outInfo.uid.length > 0 &&
            isAudioDeviceAlive(outInfo.dev)) {
            snprintf(gLastNormalOutputUid, sizeof(gLastNormalOutputUid), "%s", outInfo.uid.UTF8String);
        }

        const bool automaticInput = [[NSUserDefaults standardUserDefaults] boolForKey:@"AutomaticInputRouting"];
        bool guardActive = automaticInput && isOtherBluetoothOutputDefault(outInfo);
        const char *outNameC = (outInfo.name && outInfo.name.length > 0) ? outInfo.name.UTF8String : "";
        const char *outUidC  = (outInfo.uid  && outInfo.uid.length  > 0) ? outInfo.uid.UTF8String  : "";

        char scUid[128] = "";
        AudioDeviceID scDev = findSoundcoreInputDevice(scUid, sizeof(scUid));

        if (!automaticInput) {
            // Leave all input choices to macOS, including on wake and device changes.
            if (gLastTscoGuardState != 0)
                logMsg("Manual macOS input selection active");
            gLastTscoGuardState = 0;
            gLastTscoGuardOutUid[0] = '\0';
            if (scDev != kAudioObjectUnknown) ensureInputVolumeUnmuted(scDev);
        } else if (guardActive) {
            if (gLastTscoGuardState != 1 || strcmp(gLastTscoGuardOutUid, outUidC) != 0) {
                gLastTscoGuardState = 1;
                snprintf(gLastTscoGuardOutUid, sizeof(gLastTscoGuardOutUid), "%s", outUidC);
                logMsg("AirPods/BT output active (%s) — keeping macOS Default Input on MacBook Pro Microphone to prevent AVFAudio/corespeechd btfo=1 (tsco) collision (Hex, T3 Code & PC bridge still use soundcore Work directly)",
                       outNameC[0] ? outNameC : "(unknown)");
            }
            AudioDeviceID builtIn = findBuiltInMicDevice();
            if (builtIn != kAudioObjectUnknown && curIn != builtIn) {
                char builtName[128] = "";
                getAudioDeviceName(builtIn, builtName, sizeof(builtName));
                if (setDefaultInputDevice(builtIn)) {
                    logMsg("AirPods tsco guard (%s): switched DefaultInput '%s' (dev=%u) -> '%s' (dev=%u)",
                           why, curName[0] ? curName : "(unknown)", (unsigned)curIn,
                           builtName[0] ? builtName : "MacBook Pro Microphone", (unsigned)builtIn);
                }
            }
            if (scDev != kAudioObjectUnknown) {
                ensureInputVolumeUnmuted(scDev);
            }
        } else {
            if (gLastTscoGuardState == 1) {
                logMsg("AirPods/BT output inactive (%s) — lifting btfo=1 (tsco) guard; normal Default Input policy restored",
                       outNameC[0] ? outNameC : "(unknown)");
            }
            gLastTscoGuardState = 0;
            gLastTscoGuardOutUid[0] = '\0';

            if (scDev != kAudioObjectUnknown) {
                if (curIn != scDev) {
                    if (setDefaultInputDevice(scDev)) {
                        logMsg("Enforced Mac DefaultInput (%s): '%s' (dev=%u) -> 'soundcore Work' (dev=%u)",
                               why, curName[0] ? curName : "(unknown)", (unsigned)curIn, (unsigned)scDev);
                    }
                }
                ensureInputVolumeUnmuted(scDev);
            } else {
                UInt32 curInTransport = getAudioDeviceTransportType(curIn);
                if (isBluetoothTransport(curInTransport) ||
                    (curName[0] != '\0' && strcasestr(curName, "AirPods") != NULL)) {
                    AudioDeviceID builtIn = findBuiltInMicDevice();
                    if (builtIn != kAudioObjectUnknown && curIn != builtIn) {
                        char builtName[128] = "";
                        getAudioDeviceName(builtIn, builtName, sizeof(builtName));
                        if (setDefaultInputDevice(builtIn)) {
                            logMsg("AirPods/BT input guard (%s): soundcore Work offline, switched DefaultInput '%s' (dev=%u) -> '%s' (dev=%u)",
                                   why, curName[0] ? curName : "(unknown)", (unsigned)curIn,
                                   builtName[0] ? builtName : "MacBook Pro Microphone", (unsigned)builtIn);
                        }
                    }
                }
            }
        }

        AudioDeviceID finalIn = getDefaultInputDevice();
        char finalName[256] = "";
        getAudioDeviceName(finalIn, finalName, sizeof(finalName));

        pthread_mutex_lock(&gStateLock);
        snprintf(gMacDefaultInputName, sizeof(gMacDefaultInputName), "%s", finalName);
        snprintf(gMacDefaultOutputName, sizeof(gMacDefaultOutputName), "%s", outNameC);
        gAirpodsTscoGuardActive = guardActive;
        writeStatusFileLocked();
        pthread_mutex_unlock(&gStateLock);
    }
}

static void enforceDefaultInputPolicyAsync(const char *reason) {
    const char *why = reason ? reason : "async";
    if (!gAudioDevQueue) {
        enforceDefaultInputPolicy(why);
        return;
    }
    dispatch_async(gAudioDevQueue, ^{
        enforceDefaultInputPolicy(why);
    });
}

static bool sendAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        sent += (size_t)n;
    }
    return true;
}

// Must ONLY be called on gNetSendQueue!
static bool sendPacketRawFd(int fd, uint8_t type, uint8_t flags, const void *payload, uint32_t len) {
    if (fd < 0) return false;
    FrameHeader hdr;
    hdr.magic[0] = 'S';
    hdr.magic[1] = 'M';
    hdr.type = type;
    hdr.flags = flags;
    hdr.payload_len = len;

    bool ok = sendAll(fd, &hdr, sizeof(hdr));
    if (ok && len > 0 && payload) {
        ok = sendAll(fd, payload, len);
    }
    return ok;
}

// Non-blocking enqueue onto gNetSendQueue (safe to call while holding gStateLock or on main thread).
// Verifies gActiveSendGen == targetGen before writing so a closed/reused fd is NEVER written to.
static bool enqueueSendPacketLocked(uint8_t type, uint8_t flags, const void *payload, uint32_t len) {
    if (gClientFd < 0 || !gNetSendQueue) return false;
    uint64_t targetGen = gClientGen;
    NSData *payloadCopy = (len > 0 && payload) ? [NSData dataWithBytes:payload length:len] : nil;
    dispatch_async(gNetSendQueue, ^{
        if (gActiveSendFd < 0 || gActiveSendGen != targetGen) return;
        const void *bytes = payloadCopy ? payloadCopy.bytes : NULL;
        uint32_t plen = payloadCopy ? (uint32_t)payloadCopy.length : 0;
        if (!sendPacketRawFd(gActiveSendFd, type, flags, bytes, plen)) {
            logMsg("TCP send failed (type=0x%02x errno=%d); shutting down client socket", (unsigned)type, errno);
            shutdown(gActiveSendFd, SHUT_RDWR);
            gActiveSendFd = -1;
        }
    });
    return true;
}

static bool recvAllTimeout(int fd, void *buf, size_t len, int timeoutMs) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < len) {
        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        int r = poll(&pfd, 1, timeoutMs);
        if (r < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (r == 0) return false;
        ssize_t n = recv(fd, p + got, len - got, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return false;
        }
        got += (size_t)n;
    }
    return true;
}

static bool shouldCaptureLocked(void) {
    return gClientRequestedCapture || gPendantCaptureOwned;
}

static void refreshCachedSoundcoreDeviceLocked(bool force) {
    uint64_t now = nowMs();
    if (!force && gLastDeviceScanMs != 0ULL && elapsedMs(now, gLastDeviceScanMs) < 5000ULL) {
        return;
    }
    char uid[128] = "";
    AudioDeviceID prevDev = gCachedSoundcoreDev;
    AudioDeviceID dev = findSoundcoreInputDevice(uid, sizeof(uid));
    gCachedSoundcoreDev = dev;
    snprintf(gCachedSoundcoreUid, sizeof(gCachedSoundcoreUid), "%s", uid);
    gLastDeviceScanMs = now;
    if (dev != prevDev) {
        updateSoundcoreRunningListenerAsync(dev);
    }
}

static uint8_t computeStatusLocked(void) {
    AVAuthorizationStatus auth = (AVAuthorizationStatus)atomic_load_explicit(&gCachedMicAuth, memory_order_acquire);
    if (auth != AVAuthorizationStatusAuthorized) {
        return STATUS_MIC_PERMISSION_REQUIRED;
    }
    if (gStreaming) {
        return STATUS_STREAMING;
    }
    refreshCachedSoundcoreDeviceLocked(false);
    if (gCachedSoundcoreDev == kAudioObjectUnknown) {
        return STATUS_DEVICE_OFFLINE;
    }
    return STATUS_READY;
}

static void jsonEscapeString(const char *src, char *dst, size_t cap) {
    if (!dst || cap == 0) return;
    size_t j = 0;
    if (src) {
        for (size_t i = 0; src[i] != '\0' && j + 2 < cap; i++) {
            unsigned char c = (unsigned char)src[i];
            if (c == '"' || c == '\\') {
                dst[j++] = '\\';
                dst[j++] = (char)c;
            } else if (c >= 0x20) {
                dst[j++] = (char)c;
            }
        }
    }
    dst[j] = '\0';
}

static void writeStatusFileLocked(void) {
    if (gStatusPath[0] == '\0') return;
    AVAuthorizationStatus auth = (AVAuthorizationStatus)atomic_load_explicit(&gCachedMicAuth, memory_order_acquire);
    CBManagerAuthorization btAuth = (CBManagerAuthorization)atomic_load_explicit(&gCachedBtAuth, memory_order_acquire);
    bool axTrusted = atomic_load_explicit(&gCachedAxTrusted, memory_order_acquire);
    const char *statusStr = "stopped";
    if (!gShuttingDown) {
        refreshCachedSoundcoreDeviceLocked(false);
        uint8_t st = computeStatusLocked();
        statusStr = statusName(st);
    }
    AudioDeviceID dev = gCachedSoundcoreDev;
    bool cursorOnPc = isCursorOnPC();
    bool kbTapActive = atomic_load_explicit(&gKeyboardTapActive, memory_order_acquire);
    bool cursorShieldReady = atomic_load_explicit(&gCursorShieldReady, memory_order_acquire);
    bool hbActive = (!gShuttingDown && gRfcommConnected && !gPendantSystemSleeping && gPendantHbWindowActive);
    uint64_t hbAcks = atomic_load_explicit(&gPendantHbAcks, memory_order_relaxed);
    const char *activeTarget = gShuttingDown ? "none" : derivedActiveDictationTargetLocked(nowMs());

    char escDefaultInput[512];
    char escDefaultOutput[512];
    jsonEscapeString(gMacDefaultInputName, escDefaultInput, sizeof(escDefaultInput));
    jsonEscapeString(gMacDefaultOutputName, escDefaultOutput, sizeof(escDefaultOutput));

    char jsonBuf[4096];
    int written = snprintf(jsonBuf, sizeof(jsonBuf),
            "{\n"
            "  \"pid\": %d,\n"
            "  \"port\": %u,\n"
            "  \"status\": \"%s\",\n"
            "  \"tcc_auth\": %ld,\n"
            "  \"bt_auth\": %ld,\n"
            "  \"ax_trusted\": %s,\n"
            "  \"keyboard_tap_active\": %s,\n"
            "  \"cursor_shield_ready\": %s,\n"
            "  \"cursor_on_pc\": %s,\n"
            "  \"mac_default_input\": \"%s\",\n"
            "  \"mac_default_output\": \"%s\",\n"
            "  \"airpods_tsco_guard_active\": %s,\n"
            "  \"device_online\": %s,\n"
            "  \"device_id\": %u,\n"
            "  \"device_uid\": \"%s\",\n"
            "  \"external_audio_active\": %s,\n"
            "  \"pendant_rfcomm_connected\": %s,\n"
            "  \"pendant_fw\": \"%s\",\n"
            "  \"pendant_mode\": %d,\n"
            "  \"pendant_mic_on\": %d,\n"
            "  \"pendant_bat\": %d,\n"
            "  \"pendant_case_bat\": %d,\n"
            "  \"pendant_color\": \"%s\",\n"
            "  \"pendant_hb_active\": %s,\n"
            "  \"pendant_first_hb_acked\": %s,\n"
            "  \"pendant_hb_acks\": %llu,\n"
            "  \"pendant_idle_checks\": %llu,\n"
            "  \"pendant_last_reply_unix\": %lld,\n"
            "  \"rfcomm_reopens\": %llu,\n"
            "  \"last_rfcomm_reopen_reason\": \"%s\",\n"
            "  \"rfcomm_open_failures\": %u,\n"
            "  \"rfcomm_contention\": %s,\n"
            "  \"active_dictation_target\": \"%s\",\n"
            "  \"double_tap_count\": %llu,\n"
            "  \"last_double_tap_route\": \"%s\",\n"
            "  \"pendant_taps_this_link\": %llu,\n"
            "  \"pendant_last_tap_unix\": %lld,\n"
            "  \"pendant_link_since_unix\": %lld,\n"
            "  \"hfp_lost_on_live_acl\": %s,\n"
            "  \"hard_reestablishes\": %llu,\n"
            "  \"last_hard_reestablish_reason\": \"%s\",\n"
            "  \"client_connected\": %s,\n"
            "  \"client_peer\": \"%s\",\n"
            "  \"client_vbcable_ready\": %s,\n"
            "  \"client_capture_active\": %s,\n"
            "  \"client_other_capture\": %s,\n"
            "  \"ignored_stop_replies\": %llu,\n"
            "  \"blocked_starts\": %llu,\n"
            "  \"want_stream\": %s,\n"
            "  \"streaming\": %s,\n"
            "  \"sco_deadzone_guards\": %llu,\n"
            "  \"packets_sent\": %llu,\n"
            "  \"packets_dropped\": %llu\n"
            "}\n",
            getpid(),
            (unsigned)gListenPort,
            statusStr,
            (long)auth,
            (long)btAuth,
            axTrusted ? "true" : "false",
            kbTapActive ? "true" : "false",
            cursorShieldReady ? "true" : "false",
            cursorOnPc ? "true" : "false",
            escDefaultInput,
            escDefaultOutput,
            gAirpodsTscoGuardActive ? "true" : "false",
            dev != kAudioObjectUnknown ? "true" : "false",
            (unsigned)dev,
            gCachedSoundcoreUid,
            gExternalAudioActive ? "true" : "false",
            gRfcommConnected ? "true" : "false",
            gPendantFirmware,
            gPendantMode,
            gPendantMicOn,
            gPendantBattery,
            gPendantCaseBattery,
            gPendantColor,
            hbActive ? "true" : "false",
            gPendantFirstHbAcked ? "true" : "false",
            (unsigned long long)hbAcks,
            (unsigned long long)atomic_load(&gPendantIdleChecks),
            (long long)atomic_load(&gPendantLastReplyUnix),
            (unsigned long long)gRfcommReopens,
            gLastRfcommReopenReason,
            (unsigned)gRfcommOpenFailures,
            gRfcommContention ? "true" : "false",
            activeTarget,
            (unsigned long long)gDoubleTapCount,
            gLastDoubleTapRoute,
            (unsigned long long)gTapsThisLink,
            (long long)gLastTapUnix,
            (long long)gLinkSeenSinceUnix,
            gHfpLostOnLiveAcl ? "true" : "false",
            (unsigned long long)gHardReestablishes,
            gLastHardReestablishReason,
            gClientFd >= 0 ? "true" : "false",
            gClientPeer,
            gClientVbcableReady ? "true" : "false",
            gClientCaptureActive ? "true" : "false",
            gClientOtherCapture ? "true" : "false",
            (unsigned long long)atomic_load(&gIgnoredStopReplies),
            (unsigned long long)gBlockedStarts,
            shouldCaptureLocked() ? "true" : "false",
            gStreaming ? "true" : "false",
            (unsigned long long)gScoDeadzoneGuards,
            (unsigned long long)atomic_load(&gPacketsSent),
            (unsigned long long)atomic_load(&gPacketsDropped));
    if (written <= 0 || (size_t)written >= sizeof(jsonBuf)) return;
    if (strcmp(jsonBuf, gLastStatusJson) == 0) return;

    char tmpPath[540];
    snprintf(tmpPath, sizeof(tmpPath), "%s.tmp", gStatusPath);
    FILE *f = fopen(tmpPath, "w");
    if (!f) return;
    fwrite(jsonBuf, 1, (size_t)written, f);
    fclose(f);
    if (rename(tmpPath, gStatusPath) == 0) {
        memcpy(gLastStatusJson, jsonBuf, (size_t)written + 1);
    }
}

static void notifyClientStatusLocked(const char *msg) {
    uint8_t st = computeStatusLocked();
    writeStatusFileLocked();
    if (gClientFd >= 0) {
        const char *text = msg ? msg : statusName(st);
        enqueueSendPacketLocked(PKT_STATUS, st, text, (uint32_t)strlen(text));
    }
}

// Forward declarations for pendant controller & CoreAudio process/running helpers
typedef struct {
    bool typelessRunning;
    bool otherInputRunning, t3Input, unrelatedInput;
    bool soundcoreRunning;
    bool otherExternalRunning;
    bool apiAvailable;
    char otherProcessDesc[128];
} AudioProcessSnapshot;

static void sendPendantStopDictationAsync(void);
static void notifyPendantDictationStartedAsync(void);
static void notifyPendantDictationStoppedAsync(void);
static void notifyPendantCoreAudioReappearedAsync(void);
static void notifyPendantCoreAudioDisappearedAsync(void);
static bool isAudioDeviceRunningSomewhere(AudioDeviceID dev);
static AudioProcessSnapshot queryAudioProcessSnapshot(void);
static bool cancelDeferredMacStartLocked(const char *reason);

// ============================================================================
// Mac Typeless Keyboard Shortcut Router (kCGSessionEventTap) + Tagged Key Post
// ============================================================================

static const int64_t kBridgeEventUserData = 0x534D4231LL; // "SMB1"
static const CGEventFlags kShortcutTrackedModifiers =
    kCGEventFlagMaskCommand | kCGEventFlagMaskControl |
    kCGEventFlagMaskShift | kCGEventFlagMaskAlternate |
    kCGEventFlagMaskSecondaryFn;

static CFMachPortRef gKbEventTap = NULL;
static CFRunLoopSourceRef gKbEventTapSource = NULL;
static bool gKbDictationCandidate = false;
static CGEventTimestamp gKbDictationStart = 0;
static int gKbPendingChord = -1;
static const char *gKbPendingChordName = NULL;
static int gKbConsumedKey = -1;
static bool gKbPendingKeyUp = false;

static void clearKbShortcutState(void) {
    gKbDictationCandidate = false;
    gKbPendingChord = -1;
    gKbPendingChordName = NULL;
    gKbConsumedKey = -1;
}

static void postTaggedMacKey(CGKeyCode key, bool down) {
    CGEventRef ev = CGEventCreateKeyboardEvent(NULL, key, down);
    if (ev) {
        CGEventSetFlags(ev, 0);
        CGEventSetIntegerValueField(ev, kCGEventSourceUserData, kBridgeEventUserData);
        CGEventPost(kCGSessionEventTap, ev);
        CFRelease(ev);
    }
}

// Post F18 tap (100ms hold: above React 18 batching, well under Typeless 600ms LONG_PRESS_MS)
// Serialize control calls without blocking Bluetooth callbacks or CoreAudio.
static void controlHex(BOOL start) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("local.soundcore.hex", DISPATCH_QUEUE_SERIAL); });
    uint64_t requested = nowMs();
    dispatch_async(queue, ^{
        @autoreleasepool {
            if (elapsedMs(nowMs(),requested) > 2500) return;
            NSString *exe = [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/Hex.app/Contents/MacOS/hex"];
            NSString *verb = start ? @"start" : @"stop";
            for (int attempt = 0; attempt < 3; attempt++) {
                NSTask *task = [NSTask new];
                task.executableURL = [NSURL fileURLWithPath:exe];
                task.arguments = attempt == 1 ? @[@"start"] : @[@"dictation",verb];
                task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
                task.standardError = [NSFileHandle fileHandleWithNullDevice];
                NSError *err = nil;
                if (![task launchAndReturnError:&err]) {
                    logMsg("Hex launch failed: %ld",(long)err.code);
                    break;
                }
                for (int i=0; i<120 && task.running; i++) [NSThread sleepForTimeInterval:0.02];
                if (task.running) { [task terminate]; logMsg("Hex control timed out"); break; }
                int rc = task.terminationStatus;
                logMsg("Hex %s rc=%d",attempt==1?"launch":verb.UTF8String,rc);
                if (attempt==0 && start && rc==3) continue;
                if (attempt==1 && rc==0 && elapsedMs(nowMs(),requested)<2500) continue;
                break;
            }
        }
    });
}

static void triggerMacKeyboardShortcut(CGKeyCode key, const char *triggerName) {
    if (gKbPendingKeyUp) return;
    gKbPendingKeyUp = true;
    const char *label = triggerName ? triggerName : "shortcut";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (atomic_load_explicit(&gCursorOnPC, memory_order_acquire) != 0) {
            gKbPendingKeyUp = false;
            return;
        }
        AudioProcessSnapshot snap = queryAudioProcessSnapshot();
        uint64_t now = nowMs();
        bool armedPending = false;
        pthread_mutex_lock(&gStateLock);
        gObservedTypelessRunning = snap.typelessRunning;
        cancelDeferredMacStartLocked("keyboard_shortcut");
        if (!snap.typelessRunning) {
            gMacCancelOnOpen = false;
            gMacStartPendingUntil = now + 3500ULL;
            gPendingPendantStopSync = false;
            gNeedMacStopSync = false;
            armedPending = true;
        } else {
            gMacStartPendingUntil = 0ULL;
            gMacCancelOnOpen = false;
        }
        writeStatusFileLocked();
        pthread_mutex_unlock(&gStateLock);
        if (armedPending) {
            notifyPendantDictationStartedAsync();
        }
        logMsg("Mac keyboard shortcut: %s (typeless_running=%d%s)",
               label,
               snap.typelessRunning ? 1 : 0,
               armedPending ? ", armed mac_start_pending=3.5s" : "");
        postTaggedMacKey(key, true);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            postTaggedMacKey(key, false);
            gKbPendingKeyUp = false;
        });
    });
}

static CGEventRef keyboardShortcutEventTapCallback(CGEventTapProxy proxy,
                                                   CGEventType type,
                                                   CGEventRef event,
                                                   void *context) {
    (void)proxy;
    (void)context;

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        clearKbShortcutState();
        if (gKbEventTap) {
            CGEventTapEnable(gKbEventTap, true);
            bool enabled = CGEventTapIsEnabled(gKbEventTap);
            atomic_store_explicit(&gKeyboardTapActive, enabled, memory_order_release);
            logMsg("Keyboard shortcut event tap disabled (%s); re-enable -> %s",
                   type == kCGEventTapDisabledByTimeout ? "timeout" : "user-input",
                   enabled ? "ACTIVE" : "FAILED");
        }
        return event;
    }

    // Pass our own tagged F18/F19/F20 synthetic events straight through untouched.
    // Must stay ABOVE the local-key fail-safe so our synthetic 0x534D4231 events never trip it.
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == kBridgeEventUserData) {
        return event;
    }

    // O(1) atomic read (zero disk I/O): while cursor is on Windows PC, synergy-core swallows
    // all real clicks/keys at kCGHIDEventTap. If any real local click or KeyDown reaches
    // kCGSessionEventTap, the user is back on Mac -> restore local cursor asynchronously.
    // Otherwise clear any pending shortcut state and pass events untouched.
    if (atomic_load_explicit(&gCursorOnPC, memory_order_acquire) != 0) {
        if (type == kCGEventKeyDown ||
            type == kCGEventLeftMouseDown ||
            type == kCGEventRightMouseDown ||
            type == kCGEventOtherMouseDown) {
            setCursorOnPCState(0, "fail-safe: local click/key reached session tap");
        } else {
            clearKbShortcutState();
            return event;
        }
    }

    const CGEventFlags flags = CGEventGetFlags(event);
    const CGEventFlags held = flags & kShortcutTrackedModifiers;

    if (type == kCGEventKeyDown || type == kCGEventKeyUp) {
        if (type == kCGEventKeyDown) gKbDictationCandidate = false;
        const bool chordModifiers =
            (held == (kCGEventFlagMaskControl | kCGEventFlagMaskAlternate)) &&
            ((flags & NX_DEVICELCTLKEYMASK) != 0) &&
            ((flags & NX_DEVICELALTKEYMASK) != 0) &&
            ((flags & (NX_DEVICERCTLKEYMASK | NX_DEVICERALTKEYMASK)) == 0);
        if (gKbConsumedKey < 0 && (type != kCGEventKeyDown || !chordModifiers)) {
            if (type == kCGEventKeyDown) {
                gKbPendingChord = -1;
                gKbPendingChordName = NULL;
            }
            return event;
        }
        const CGKeyCode key = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (gKbConsumedKey == (int)key) {
            if (type == kCGEventKeyUp) {
                gKbConsumedKey = -1;
                return NULL;
            }
            if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) return NULL;
            gKbConsumedKey = -1;
        }
        if (type != kCGEventKeyDown) return event;
        gKbPendingChord = -1;
        gKbPendingChordName = NULL;
        if (!chordModifiers) return event;
        switch (key) {
            case kVK_ANSI_D: gKbPendingChord = kVK_F18; gKbPendingChordName = "LCtrl+LOpt+D->F18"; break;
            case kVK_ANSI_A: gKbPendingChord = kVK_F19; gKbPendingChordName = "LCtrl+LOpt+A->F19"; break;
            case kVK_ANSI_T: gKbPendingChord = kVK_F20; gKbPendingChordName = "LCtrl+LOpt+T->F20"; break;
            default: return event;
        }
        if (atomic_load_explicit(&gCursorOnPC, memory_order_acquire) != 0) {
            clearKbShortcutState();
            return event;
        }
        gKbConsumedKey = (int)key;
        return NULL;
    }

    if (type != kCGEventFlagsChanged) {
        // Mouse click while holding a modifier cancels tap/chord candidates.
        gKbDictationCandidate = false;
        gKbPendingChord = -1;
        gKbPendingChordName = NULL;
        return event;
    }

    const CGKeyCode key = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    if (!gKbDictationCandidate && gKbPendingChord < 0 && key != kVK_RightCommand) {
        return event;
    }
    if (atomic_load_explicit(&gCursorOnPC, memory_order_acquire) != 0) {
        clearKbShortcutState();
        return event;
    }

    if (key == kVK_RightCommand) {
        if (held == kCGEventFlagMaskCommand &&
            (flags & NX_DEVICERCMDKEYMASK) &&
            !(flags & NX_DEVICELCMDKEYMASK)) {
            gKbDictationCandidate = true;
            gKbDictationStart = CGEventGetTimestamp(event);
        } else {
            CGEventTimestamp ts = CGEventGetTimestamp(event);
            uint64_t holdNs = (ts > gKbDictationStart) ? (uint64_t)(ts - gKbDictationStart) : 0ULL;
            if (gKbDictationCandidate && held == 0 && holdNs <= 400ULL * NSEC_PER_MSEC) {
                triggerMacKeyboardShortcut((CGKeyCode)kVK_F18, "RightCmd->F18");
            }
            gKbDictationCandidate = false;
        }
    } else {
        gKbDictationCandidate = false;
    }

    if (gKbPendingChord >= 0) {
        if (held == 0) {
            triggerMacKeyboardShortcut((CGKeyCode)gKbPendingChord, gKbPendingChordName);
            gKbPendingChord = -1;
            gKbPendingChordName = NULL;
        } else if ((held & ~(kCGEventFlagMaskControl | kCGEventFlagMaskAlternate)) != 0) {
            gKbPendingChord = -1;
            gKbPendingChordName = NULL;
        }
    }
    return event;
}

static void teardownKeyboardEventTapOnMain(void) {
    if (gKbEventTapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), gKbEventTapSource, kCFRunLoopCommonModes);
        CFRelease(gKbEventTapSource);
        gKbEventTapSource = NULL;
    }
    if (gKbEventTap) {
        CGEventTapEnable(gKbEventTap, false);
        CFRelease(gKbEventTap);
        gKbEventTap = NULL;
    }
    clearKbShortcutState();
    atomic_store_explicit(&gKeyboardTapActive, false, memory_order_release);
}

static bool ensureKeyboardEventTapOnMain(void) {
    if (!atomic_load_explicit(&gCachedAxTrusted, memory_order_acquire)) {
        if (gKbEventTap) teardownKeyboardEventTapOnMain();
        atomic_store_explicit(&gKeyboardTapActive, false, memory_order_release);
        return false;
    }
    if (gKbEventTap) {
        if (!CGEventTapIsEnabled(gKbEventTap)) {
            CGEventTapEnable(gKbEventTap, true);
        }
        bool enabled = CGEventTapIsEnabled(gKbEventTap);
        bool prev = atomic_exchange_explicit(&gKeyboardTapActive, enabled, memory_order_acq_rel);
        if (enabled && !prev) {
            logMsg("Keyboard shortcut event tap ACTIVE (RightCmd->F18, LCtrl+LOpt+D/A/T->F18/F19/F20)");
        }
        return enabled;
    }

    CGEventMask mask =
        CGEventMaskBit(kCGEventFlagsChanged) |
        CGEventMaskBit(kCGEventKeyDown) |
        CGEventMaskBit(kCGEventKeyUp) |
        CGEventMaskBit(kCGEventLeftMouseDown) |
        CGEventMaskBit(kCGEventRightMouseDown) |
        CGEventMaskBit(kCGEventOtherMouseDown);

    gKbEventTap = CGEventTapCreate(kCGSessionEventTap,
                                   kCGHeadInsertEventTap,
                                   kCGEventTapOptionDefault,
                                   mask,
                                   keyboardShortcutEventTapCallback,
                                   NULL);
    if (!gKbEventTap) {
        atomic_store_explicit(&gKeyboardTapActive, false, memory_order_release);
        return false;
    }
    gKbEventTapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, gKbEventTap, 0);
    if (!gKbEventTapSource) {
        CFRelease(gKbEventTap);
        gKbEventTap = NULL;
        atomic_store_explicit(&gKeyboardTapActive, false, memory_order_release);
        return false;
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), gKbEventTapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(gKbEventTap, true);
    bool enabled = CGEventTapIsEnabled(gKbEventTap);
    atomic_store_explicit(&gKeyboardTapActive, enabled, memory_order_release);
    if (enabled) {
        logMsg("Keyboard shortcut event tap ACTIVE (RightCmd->F18, LCtrl+LOpt+D/A/T->F18/F19/F20)");
    } else {
        logMsg("WARNING: Keyboard shortcut event tap created but could not be enabled");
    }
    return enabled;
}

// Real-time AUHAL callback: NEVER block, NEVER take mutexes, NEVER call send().
static OSStatus auhalInputCallback(void *inRefCon,
                                   AudioUnitRenderActionFlags *ioActionFlags,
                                   const AudioTimeStamp *inTimeStamp,
                                   UInt32 inBusNumber,
                                   UInt32 inNumberFrames,
                                   AudioBufferList *ioData) {
    (void)ioData;
    AudioUnit au = (AudioUnit)inRefCon;
    if (!au || inNumberFrames == 0 || inNumberFrames > 4096) return noErr;

    memset(gRenderScratch, 0, inNumberFrames * sizeof(int16_t));
    AudioBufferList abl;
    abl.mNumberBuffers = 1;
    abl.mBuffers[0].mNumberChannels = 1;
    abl.mBuffers[0].mDataByteSize = inNumberFrames * sizeof(int16_t);
    abl.mBuffers[0].mData = gRenderScratch;

    OSStatus err = AudioUnitRender(au, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, &abl);
    if (err != noErr) return err;

    uint32_t offset = 0;
    bool pushedAny = false;
    while (offset < inNumberFrames) {
        uint32_t need = kFrameSamples - gAccumPos;
        uint32_t avail = inNumberFrames - offset;
        uint32_t take = avail < need ? avail : need;
        memcpy(gAccum + gAccumPos, gRenderScratch + offset, take * sizeof(int16_t));
        gAccumPos += take;
        offset += take;

        if (gAccumPos == kFrameSamples) {
            int32_t framePeak = 0;
            for (uint32_t i = 0; i < kFrameSamples; i++) {
                int32_t v = gAccum[i];
                int32_t av = v < 0 ? -v : v;
                if (av > framePeak) framePeak = av;
            }
            atomic_fetch_add_explicit(&gSessionFrames, 1, memory_order_relaxed);
            if (framePeak > 0) {
                atomic_fetch_add_explicit(&gSessionNonZeroFrames, 1, memory_order_relaxed);
            }
            int32_t curPeak = atomic_load_explicit(&gSessionPeak, memory_order_relaxed);
            if (framePeak > curPeak) {
                atomic_store_explicit(&gSessionPeak, framePeak, memory_order_relaxed);
            }

            uint32_t w = atomic_load_explicit(&gRingWrite, memory_order_relaxed);
            uint32_t r = atomic_load_explicit(&gRingRead, memory_order_acquire);
            if ((w - r) < kRingSlots) {
                AudioSlot *slot = &gRing[w & (kRingSlots - 1)];
                slot->seq = atomic_fetch_add_explicit(&gAudioSeq, 1, memory_order_relaxed);
                memcpy(slot->samples, gAccum, kFrameBytes);
                atomic_store_explicit(&gRingWrite, w + 1, memory_order_release);
                pushedAny = true;
            } else {
                atomic_fetch_add_explicit(&gPacketsDropped, 1, memory_order_relaxed);
            }
            gAccumPos = 0;
        }
    }

    if (pushedAny && gWakePipe[1] >= 0) {
        uint8_t b = 1;
        (void)write(gWakePipe[1], &b, 1);
    }
    return noErr;
}

static bool reconcileCaptureLocked(const char *reason);

static uint64_t computeScoDeadzoneDelayMs(uint64_t now, uint64_t *elapsedOut, bool macDictation) {
    uint64_t stoppedAt = atomic_load_explicit(&gLastSoundcoreAudioStoppedAtMs, memory_order_acquire);
    if (stoppedAt == 0ULL) {
        if (elapsedOut) *elapsedOut = 0ULL;
        return 0ULL;
    }
    uint64_t el = elapsedMs(now, stoppedAt);
    if (elapsedOut) *elapsedOut = el;
    // macOS dropped the Bluetooth audio request on a Typeless restart at 1297 ms.
    if (el >= (macDictation ? 1200ULL : 1800ULL) && el < 2500ULL) {
        uint64_t delay = 2520ULL - el;
        if (delay < 20ULL) delay = 20ULL;
        return delay;
    }
    return 0ULL;
}

static bool cancelDeferredMacStartLocked(const char *reason) {
    if (!gMacStartDeferred) return false;
    gMacStartDeferred = false;
    gMacStartDeferredGen++;
    logMsg("Cancelled deferred Mac F18 START (%s)", reason ? reason : "cancelled");
    return true;
}

static void cancelPrewarmTimerLocked(void) {
    if (gPrewarmActive) {
        gPrewarmActive = false;
        gPrewarmGen++;
    }
}

static void startPrewarmTimerLocked(void) {
    gPrewarmActive = true;
    uint64_t gen = ++gPrewarmGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), gCaptureQueue, ^{
        bool needPendantStop = false;
        pthread_mutex_lock(&gStateLock);
        if (gPrewarmActive && gPrewarmGen == gen) {
            gPrewarmActive = false;
            if (gPendantCaptureOwned && !gClientCaptureActive) {
                logMsg("PC dictation pre-warm timed out (10s without client capture_active); rolling back");
                gPcStartPendingUntil = 0ULL;
                gPendantCaptureOwned = false;
                gPendingPendantStopSync = true;
                reconcileCaptureLocked("prewarm_timeout");
                if (!gStreaming && gPendingPendantStopSync) {
                    gPendingPendantStopSync = false;
                    needPendantStop = true;
                }
                writeStatusFileLocked();
            }
        }
        pthread_mutex_unlock(&gStateLock);
        if (needPendantStop) sendPendantStopDictationAsync();
    });
}

static void stopCaptureLocked(const char *reason) {
    if (!gStreaming && !gAudioUnit) return;
    AudioUnit au = gAudioUnit;
    gAudioUnit = NULL;
    gStreaming = false;
    gActiveDeviceId = kAudioObjectUnknown;
    logMsg("Stopping AUHAL capture (%s)", reason ? reason : "idle");

    if (au) {
        AudioOutputUnitStop(au);
        AudioUnitUninitialize(au);
        AudioComponentInstanceDispose(au);
    }
    uint64_t stoppedAt = nowMs();
    atomic_store_explicit(&gLastSoundcoreAudioStoppedAtMs, stoppedAt, memory_order_release);
    gLastAuhalStoppedAtMs = stoppedAt;

    bool drainStopSync = false;
    if (gPendingPendantStopSync) {
        gPendingPendantStopSync = false;
        drainStopSync = true;
    }

    uint64_t sFrames = atomic_load_explicit(&gSessionFrames, memory_order_relaxed);
    uint64_t sNonZero = atomic_load_explicit(&gSessionNonZeroFrames, memory_order_relaxed);
    int32_t sPeak = atomic_load_explicit(&gSessionPeak, memory_order_relaxed);
    logMsg("AUHAL stop summary (%s): frames=%llu nonzero=%llu peak=%d",
           reason ? reason : "idle",
           (unsigned long long)sFrames,
           (unsigned long long)sNonZero,
           (int)sPeak);

    gAccumPos = 0;
    atomic_store(&gRingRead, atomic_load(&gRingWrite));
    writeStatusFileLocked();
    if (drainStopSync) {
        sendPendantStopDictationAsync();
    }
    notifyPendantDictationStoppedAsync();
}

static bool startCaptureLocked(void) {
    if (gStreaming && gAudioUnit) return true;

    AVAuthorizationStatus auth = (AVAuthorizationStatus)atomic_load_explicit(&gCachedMicAuth, memory_order_acquire);
    if (auth != AVAuthorizationStatusAuthorized) {
        logMsg("Cannot start capture: microphone TCC auth=%ld (need Authorized=3)", (long)auth);
        if (auth == AVAuthorizationStatusNotDetermined && !gNoTccPrompt && !gTccRequestedOnce) {
            gTccRequestedOnce = true;
            logMsg("Requesting macOS microphone permission once asynchronously...");
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
                logMsg("macOS microphone permission callback: granted=%s", granted ? "YES" : "NO");
                refreshCachedAuthStatus();
                pthread_mutex_lock(&gStateLock);
                if (granted && shouldCaptureLocked() && !gStreaming) {
                    reconcileCaptureLocked("tcc_granted");
                }
                notifyClientStatusLocked(granted ? "mic_permission_granted" : "mic_permission_denied");
                pthread_mutex_unlock(&gStateLock);
            }];
        }
        notifyClientStatusLocked("mic_permission_required");
        return false;
    }

    refreshCachedSoundcoreDeviceLocked(true);
    AudioDeviceID dev = gCachedSoundcoreDev;
    if (dev == kAudioObjectUnknown) {
        logMsg("Cannot start capture: soundcore Work input device not found");
        notifyClientStatusLocked("device_offline");
        return false;
    }

    AudioComponentDescription desc = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_HALOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
        .componentFlags = 0,
        .componentFlagsMask = 0
    };
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) {
        logMsg("AudioComponentFindNext(HALOutput) failed");
        return false;
    }

    AudioUnit au = NULL;
    OSStatus err = AudioComponentInstanceNew(comp, &au);
    if (err != noErr || !au) {
        logMsg("AudioComponentInstanceNew failed: %d", (int)err);
        return false;
    }

    UInt32 enableIO = 1, disableIO = 0;
    err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableIO, sizeof(enableIO));
    if (err == noErr) err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableIO, sizeof(disableIO));
    if (err == noErr) err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, sizeof(dev));

    AudioStreamBasicDescription fmt = {0};
    fmt.mSampleRate = (Float64)kSampleRate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mFramesPerPacket = 1;
    fmt.mChannelsPerFrame = 1;
    fmt.mBitsPerChannel = 16;
    fmt.mBytesPerPacket = 2;
    fmt.mBytesPerFrame = 2;
    if (err == noErr) err = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &fmt, sizeof(fmt));

    AURenderCallbackStruct cb = { .inputProc = auhalInputCallback, .inputProcRefCon = au };
    if (err == noErr) err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &cb, sizeof(cb));
    if (err == noErr) err = AudioUnitInitialize(au);

    if (err != noErr) {
        logMsg("AUHAL setup failed: %d", (int)err);
        AudioComponentInstanceDispose(au);
        notifyClientStatusLocked("auhal_setup_failed");
        return false;
    }

    gAccumPos = 0;
    atomic_store(&gRingRead, atomic_load(&gRingWrite));
    atomic_store_explicit(&gSessionFrames, 0, memory_order_relaxed);
    atomic_store_explicit(&gSessionNonZeroFrames, 0, memory_order_relaxed);
    atomic_store_explicit(&gSessionPeak, 0, memory_order_relaxed);

    gAudioUnit = au;
    gActiveDeviceId = dev;
    gStreaming = true;
    err = AudioOutputUnitStart(au);

    if (err != noErr) {
        logMsg("AudioOutputUnitStart failed: %d", (int)err);
        gStreaming = false;
        gAudioUnit = NULL;
        gActiveDeviceId = kAudioObjectUnknown;
        AudioUnitUninitialize(au);
        AudioComponentInstanceDispose(au);
        notifyClientStatusLocked("auhal_start_failed");
        return false;
    }

    logMsg("Started AUHAL capture on soundcore Work (dev=%u uid=%s 16kHz mono s16le)", (unsigned)dev, gCachedSoundcoreUid);
    notifyPendantDictationStartedAsync();
    notifyClientStatusLocked("streaming");
    return true;
}

// Single capture-ownership reconciliation: shouldCapture = gClientRequestedCapture || gPendantCaptureOwned.
// Applies Mac-owned SCO teardown dead-zone guard (1.80s .. 2.50s after AUHAL stop).
static bool reconcileCaptureLocked(const char *reason) {
    if (!shouldCaptureLocked()) {
        if (gCaptureStartDeferred) {
            gCaptureStartDeferred = false;
            gCaptureDeferredGen++;
            logMsg("Cancelled deferred AUHAL start (%s)", reason ? reason : "idle");
        }
        if (gStreaming || gAudioUnit) {
            stopCaptureLocked(reason);
        }
        writeStatusFileLocked();
        return true;
    }

    if (gStreaming && gAudioUnit) return true;
    if (gCaptureStartDeferred) return true;

    // Validate prerequisites before deciding whether to defer or start immediately.
    AVAuthorizationStatus auth = (AVAuthorizationStatus)atomic_load_explicit(&gCachedMicAuth, memory_order_acquire);
    if (auth != AVAuthorizationStatusAuthorized) {
        return startCaptureLocked();
    }
    refreshCachedSoundcoreDeviceLocked(true);
    if (gCachedSoundcoreDev == kAudioObjectUnknown) {
        logMsg("Cannot start capture (%s): soundcore Work input device not found", reason ? reason : "start");
        notifyClientStatusLocked("device_offline");
        return false;
    }

    uint64_t now = nowMs();
    uint64_t elMs = 0;
    uint64_t delayMs = computeScoDeadzoneDelayMs(now, &elMs, false);
    if (delayMs > 0ULL) {
        gCaptureStartDeferred = true;
        uint64_t gen = ++gCaptureDeferredGen;
        gScoDeadzoneGuards++;
        logMsg("Deferring AUHAL start by %llums (SCO teardown dead-zone guard, elapsed=%.3fs)",
               (unsigned long long)delayMs, (double)elMs / 1000.0);
        writeStatusFileLocked();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayMs * NSEC_PER_MSEC)), gCaptureQueue, ^{
            pthread_mutex_lock(&gStateLock);
            if (gCaptureStartDeferred && gCaptureDeferredGen == gen) {
                gCaptureStartDeferred = false;
                if (shouldCaptureLocked() && !gStreaming) {
                    logMsg("Executing deferred AUHAL start after SCO dead-zone guard");
                    startCaptureLocked();
                } else {
                    writeStatusFileLocked();
                }
            }
            pthread_mutex_unlock(&gStateLock);
        });
        return true;
    }

    return startCaptureLocked();
}

// ============================================================================
// Soundcore Work RFCOMM Pendant Controller (CH 12 / TOTA SPP)
// ============================================================================

@interface SoundcoreTxItem : NSObject
@property (nonatomic, strong) NSData *data;
@property (nonatomic, copy)   NSString *tag;
@end

@implementation SoundcoreTxItem
@end

// A Bluetooth audio connection can outlive the separate button channel. An
// unanswered heartbeat is evidence to probe, never a reason to drop the radio.
static const uint64_t kWarmHeartbeatWindowMs = 15ULL * 60ULL * 1000ULL;
static const uint64_t kColdHeartbeatMs = 3000ULL;
static const uint64_t kSoftReopenBackoffMs = 10000ULL;
typedef enum { LinkWait, LinkHeartbeat, LinkVerify } LinkCheck;
static LinkCheck nextLinkCheck(uint64_t now, BOOL warm, uint64_t warmStart,
                               uint64_t lastReply, uint64_t lastTx, uint32_t outstanding) {
    const uint64_t ref = lastTx ? lastTx : (warm ? warmStart : lastReply);
    if (elapsedMs(now, ref) < ((warm || outstanding) ? 3000ULL : kColdHeartbeatMs)) return LinkWait;
    return outstanding >= 3 ? LinkVerify : LinkHeartbeat;
}

static void reportButtonRefresh(uint64_t generation, uint8_t outcome) {
    pthread_mutex_lock(&gStateLock);
    if (gClientFd >= 0 && generation == gClientGen)
        enqueueSendPacketLocked(PKT_BUTTON_RESULT, outcome, NULL, 0);
    pthread_mutex_unlock(&gStateLock);
}

@interface SoundcorePendantController : NSObject <IOBluetoothRFCOMMChannelDelegate>
@property (nonatomic, strong) IOBluetoothDevice *device;
@property (nonatomic, strong) IOBluetoothRFCOMMChannel *channel;
@property (nonatomic, strong) NSMutableData *rxBuf;
@property (nonatomic, strong) NSMutableArray<SoundcoreTxItem *> *txQueue;
@property (nonatomic, strong) NSTimer *tickTimer;
@property (nonatomic, assign) BOOL opening;
@property (nonatomic, assign) BOOL open;
@property (nonatomic, assign) BOOL reconnectPending;
@property (nonatomic, assign) BOOL reopenScheduled;
@property (nonatomic, assign) BOOL hardReestablishInProgress;
@property (nonatomic, assign) BOOL systemSleeping;
@property (nonatomic, assign) BOOL pendingInitialDeviceInfo;
@property (nonatomic, assign) BOOL deviceInfoPending;
@property (nonatomic, assign) BOOL deviceInfoReady;
@property (nonatomic, assign) BOOL deviceInfoLoggedOnce;
@property (nonatomic, assign) BOOL hbWindowActive;
@property (nonatomic, assign) BOOL firstHeartbeatAcked;
@property (nonatomic, assign) BOOL wasBusy;
@property (nonatomic, assign) BOOL lastExternalAudioActive;
@property (nonatomic, assign) BOOL lastTypelessRunning;
@property (nonatomic, assign) BOOL txInFlight;
@property (nonatomic, assign) BOOL txDrainScheduled;
@property (nonatomic, copy)   NSString *txInFlightTag;
@property (nonatomic, assign) uint64_t txInFlightStartMs;
@property (nonatomic, assign) uint64_t lastTxCompleteMs;
@property (nonatomic, assign) uint64_t lastRxMs;
@property (nonatomic, assign) uint64_t partialFrameMs;
@property (nonatomic, assign) uint64_t trayRefreshGen;
@property (nonatomic, assign) uint64_t trayRefreshAtMs;
@property (nonatomic, assign) uint64_t hbWindowStartMs;
@property (nonatomic, assign) uint64_t lastHeartbeatTxMs;
@property (nonatomic, assign) uint64_t lastHeartbeatAckMs;
@property (nonatomic, assign) uint64_t deviceInfoProbeStartMs;
@property (nonatomic, assign) uint64_t lastDeviceInfoTxMs;
@property (nonatomic, assign) uint32_t deviceInfoRetries;
@property (nonatomic, assign) uint64_t lastReopenMs;
@property (nonatomic, assign) uint64_t lastHardReestablishMs;
@property (nonatomic, assign) uint64_t lastReconnectTryMs;
@property (nonatomic, assign) uint32_t rfcommOpenFailures;
@property (nonatomic, assign) uint64_t nextReconnectAllowedMs;
@property (nonatomic, assign) uint64_t coreAudioDisappearGen;
@property (nonatomic, assign) uint32_t missedHeartbeats;
@property (nonatomic, assign) uint32_t consecutiveFailures;
@property (nonatomic, assign) int lastMode;
@property (nonatomic, assign) int lastMicOn;
@property (nonatomic, assign) int lastHfp;
@property (nonatomic, assign) int lastSpp;
@property (nonatomic, assign) int lastSco;
@property (nonatomic, assign) int lastBat;
@property (nonatomic, assign) int lastCaseBat;
@property (nonatomic, copy)   NSString *lastColor;
@property (nonatomic, copy)   NSString *pendingReopenReason;
@property (nonatomic, copy)   NSString *pendingHardRearmReason;
@property (nonatomic, assign) BOOL hfpLostOnLiveAcl;
@property (nonatomic, assign) BOOL aclReleaseInFlight;
@property (nonatomic, assign) uint64_t lastAclUpMs;   // nowMs() when a fresh pendant ACL (or post-sleep session) began
@property (nonatomic, strong) IOBluetoothUserNotification *connectNotif;
@property (nonatomic, strong) IOBluetoothUserNotification *disconnectNotif;
@end

static SoundcorePendantController *gPendantCtrl = nil;

static bool isAudioDeviceRunningSomewhere(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return false;
    UInt32 running = 0;
    UInt32 sz = sizeof(running);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceIsRunningSomewhere,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &sz, &running) == noErr) {
        return running != 0;
    }
    return false;
}

static OSStatus soundcoreRunningSomewhereListener(AudioObjectID inObjectID,
                                                  UInt32 inNumberAddresses,
                                                  const AudioObjectPropertyAddress *inAddresses,
                                                  void *inClientData) {
    (void)inNumberAddresses;
    (void)inAddresses;
    (void)inClientData;
    uint32_t cur = isAudioDeviceRunningSomewhere(inObjectID) ? 1U : 0U;
    uint32_t prev = atomic_exchange_explicit(&gLastSoundcoreRunningState, cur, memory_order_acq_rel);
    if (prev == 1U && cur == 0U) {
        uint64_t stoppedAt = nowMs();
        atomic_store_explicit(&gLastSoundcoreAudioStoppedAtMs, stoppedAt, memory_order_release);
        logMsg("CoreAudio DeviceIsRunningSomewhere 1->0 on soundcore Work (dev=%u); armed SCO dead-zone clock",
               (unsigned)inObjectID);
    }
    return noErr;
}

// Must ONLY be called on gAudioDevQueue (never while holding gStateLock).
static void updateSoundcoreRunningListenerOnDevQueue(AudioDeviceID newDev) {
    if (newDev == gRunningListenerDev) return;
    AudioObjectPropertyAddress runAddr = {
        kAudioDevicePropertyDeviceIsRunningSomewhere,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (gRunningListenerDev != kAudioObjectUnknown) {
        AudioObjectRemovePropertyListener(gRunningListenerDev, &runAddr,
                                          soundcoreRunningSomewhereListener, NULL);
        logMsg("Removed DeviceIsRunningSomewhere listener from soundcore Work (old dev=%u)",
               (unsigned)gRunningListenerDev);
        gRunningListenerDev = kAudioObjectUnknown;
    }
    if (newDev != kAudioObjectUnknown) {
        OSStatus err = AudioObjectAddPropertyListener(newDev, &runAddr,
                                                      soundcoreRunningSomewhereListener, NULL);
        if (err == noErr) {
            gRunningListenerDev = newDev;
            uint32_t initRun = isAudioDeviceRunningSomewhere(newDev) ? 1U : 0U;
            atomic_store_explicit(&gLastSoundcoreRunningState, initRun, memory_order_release);
            logMsg("Registered DeviceIsRunningSomewhere listener on soundcore Work (dev=%u initial=%u)",
                   (unsigned)newDev, (unsigned)initRun);
        } else {
            logMsg("WARNING: AudioObjectAddPropertyListener(DeviceIsRunningSomewhere dev=%u) failed: %d",
                   (unsigned)newDev, (int)err);
        }
    } else {
        atomic_store_explicit(&gLastSoundcoreRunningState, 0U, memory_order_release);
    }
}

static void updateSoundcoreRunningListenerAsync(AudioDeviceID newDev) {
    if (!gAudioDevQueue) return;
    dispatch_async(gAudioDevQueue, ^{
        updateSoundcoreRunningListenerOnDevQueue(newDev);
    });
}

static bool isTypelessAudioProcess(const char *bundleId, const char *execPath) {
    if (bundleId && bundleId[0] != '\0' && strcasecmp(bundleId, "anomaly.hex") == 0) {
        return true;
    }
    if (execPath && execPath[0] != '\0' && strcasestr(execPath, "/Hex.app/") != NULL) {
        return true;
    }
    return false;
}

// Per-process CoreAudio inspection (must NOT be called while holding gStateLock).
// Distinguishes Typeless.app (including Typeless Helper AudioService) from our own
// bridge process and from external non-Typeless audio/SCO users (e.g., ChatGPT/Codex).
static void classifySharedInput(AudioProcessSnapshot *s, const char *bundle) {
    if (bundle && (!strcmp(bundle,"com.t3tools.t3code.helper") ||
                   !strcmp(bundle,"com.t3tools.t3code"))) s->t3Input=true;
    else s->unrelatedInput=true;
}

// Only the local start gate may share with T3. Keep the real busy flags for
// stop ownership, the Windows route, heartbeat suppression and radio recovery.
static bool blocksPendantStart(AudioProcessSnapshot s, bool pc) {
    return s.otherExternalRunning && (pc || !s.t3Input || s.unrelatedInput);
}

static AudioProcessSnapshot queryAudioProcessSnapshot(void) {
    AudioProcessSnapshot snap;
    memset(&snap, 0, sizeof(snap));

    pthread_mutex_lock(&gStateLock);
    AudioDeviceID scDev = gCachedSoundcoreDev;
    bool bridgeStreaming = gStreaming;
    bool prevTypeless = gObservedTypelessRunning;
    uint64_t macStopGraceUntil = gMacStopGraceUntil;
    uint64_t lastAuhalStopped = gLastAuhalStoppedAtMs;
    uint64_t lastTypelessStopped = gLastTypelessStoppedAtMs;
    pthread_mutex_unlock(&gStateLock);

    uint64_t now = nowMs();
    snap.soundcoreRunning = isAudioDeviceRunningSomewhere(scDev);

    AudioObjectPropertyAddress listAddr = {
        kAudioHardwarePropertyProcessObjectList,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &listAddr, 0, NULL, &size) == noErr) {
        snap.apiAvailable = true;
        if (size >= sizeof(AudioObjectID)) {
            AudioObjectID *objs = (AudioObjectID *)malloc(size);
            if (objs) {
                if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &listAddr, 0, NULL, &size, objs) == noErr) {
                    UInt32 count = size / sizeof(AudioObjectID);
                    pid_t myPid = getpid();
                    AudioObjectPropertyAddress runInAddr = {
                        kAudioProcessPropertyIsRunningInput,
                        kAudioObjectPropertyScopeGlobal,
                        kAudioObjectPropertyElementMain
                    };
                    AudioObjectPropertyAddress pidAddr = {
                        kAudioProcessPropertyPID,
                        kAudioObjectPropertyScopeGlobal,
                        kAudioObjectPropertyElementMain
                    };
                    AudioObjectPropertyAddress bidAddr = {
                        kAudioProcessPropertyBundleID,
                        kAudioObjectPropertyScopeGlobal,
                        kAudioObjectPropertyElementMain
                    };
                    for (UInt32 i = 0; i < count; i++) {
                        UInt32 runIn = 0;
                        UInt32 rSz = sizeof(runIn);
                        if (AudioObjectGetPropertyData(objs[i], &runInAddr, 0, NULL, &rSz, &runIn) != noErr ||
                            runIn == 0) {
                            continue;
                        }
                        pid_t pid = 0;
                        UInt32 pSz = sizeof(pid);
                        if (AudioObjectGetPropertyData(objs[i], &pidAddr, 0, NULL, &pSz, &pid) != noErr) {
                            pid = 0;
                        }
                        if (pid == myPid) {
                            continue;
                        }
                        char bidBuf[256] = "";
                        CFStringRef bid = NULL;
                        UInt32 bSz = sizeof(bid);
                        if (AudioObjectGetPropertyData(objs[i], &bidAddr, 0, NULL, &bSz, &bid) == noErr && bid) {
                            CFStringGetCString(bid, bidBuf, sizeof(bidBuf), kCFStringEncodingUTF8);
                            CFRelease(bid);
                        }
                        char pathBuf[PROC_PIDPATHINFO_MAXSIZE] = "";
                        if (pid > 0) {
                            if (proc_pidpath(pid, pathBuf, sizeof(pathBuf)) <= 0) {
                                pathBuf[0] = '\0';
                            }
                        }
                        if (isTypelessAudioProcess(bidBuf, pathBuf)) {
                            snap.typelessRunning = true;
                        } else {
                            snap.otherInputRunning = true;
                            classifySharedInput(&snap,bidBuf);
                            if (snap.otherProcessDesc[0] == '\0') {
                                if (bidBuf[0] != '\0') {
                                    snprintf(snap.otherProcessDesc, sizeof(snap.otherProcessDesc),
                                             "%s (pid=%d)", bidBuf, (int)pid);
                                } else if (pathBuf[0] != '\0') {
                                    const char *base = strrchr(pathBuf, '/');
                                    snprintf(snap.otherProcessDesc, sizeof(snap.otherProcessDesc),
                                             "%s (pid=%d)", base ? (base + 1) : pathBuf, (int)pid);
                                } else {
                                    snprintf(snap.otherProcessDesc, sizeof(snap.otherProcessDesc),
                                             "pid=%d", (int)pid);
                                }
                            }
                        }
                    }
                }
                free(objs);
            }
        }
    }

    bool typelessJustDropped = (prevTypeless && !snap.typelessRunning);
    bool inStopGrace = (now < macStopGraceUntil) ||
                       typelessJustDropped ||
                       (lastAuhalStopped > 0ULL && elapsedMs(now, lastAuhalStopped) < 700ULL) ||
                       (lastTypelessStopped > 0ULL && elapsedMs(now, lastTypelessStopped) < 700ULL);
    if (snap.apiAvailable) {
        snap.otherExternalRunning =
            (snap.otherInputRunning && snap.soundcoreRunning) ||
            (snap.soundcoreRunning && !bridgeStreaming && !snap.typelessRunning && !inStopGrace);
    } else {
        snap.otherExternalRunning = (snap.soundcoreRunning && !bridgeStreaming && !inStopGrace);
    }
    if (snap.otherExternalRunning && snap.otherProcessDesc[0] == '\0') {
        snprintf(snap.otherProcessDesc, sizeof(snap.otherProcessDesc), "soundcore-sco");
    }
    return snap;
}

static int normalizeD3200Battery(uint8_t raw) {
    if (raw <= 9) return (int)(raw + 1) * 10;
    if (raw == 10) return 100;
    if (raw <= 100) return (int)raw;
    return -1;
}

// Main run loop only. A transport ACK cannot prove that a physical gesture
// occurred. Never reset the radio just because the user has not tapped.
typedef struct {
    uint64_t absentSince, idleSince, lastLaunch, lastReset, firstMiss, secondMiss;
    bool restoredAppPending;
} DictationRecovery;
typedef enum { RecoveryWait, RecoveryLaunch, RecoveryAppLink, RecoveryStartLink } RecoveryStep;

static void observeMacStart(DictationRecovery *r, uint64_t now, bool recording, bool missed) {
    if (recording) {
        r->firstMiss = r->secondMiss = 0;
        r->restoredAppPending = false;
    } else if (missed) {
        if (r->firstMiss && elapsedMs(now,r->firstMiss) <= 90000)
            r->secondMiss = now;
        else {
            r->firstMiss = now;
            r->secondMiss = 0;
        }
    }
}

static RecoveryStep recoveryStep(DictationRecovery *r, uint64_t now, bool running,
                                 bool idle, bool ready) {
    if (!running) {
        if (!r->absentSince) r->absentSince = now;
    } else r->absentSince = 0;
    if (!idle) { r->idleSince = 0; return RecoveryWait; }
    if (!r->idleSince) r->idleSince = now;
    if (elapsedMs(now,r->idleSince) < 4000) return RecoveryWait;
    if (!running) {
        if (elapsedMs(now,r->absentSince) < 10000 ||
            (r->lastLaunch && elapsedMs(now,r->lastLaunch) < 60000)) return RecoveryWait;
        r->lastLaunch = now;
        r->restoredAppPending = true;
        return RecoveryLaunch;
    }
    bool restored = r->restoredAppPending && elapsedMs(now,r->lastLaunch) <= 30000;
    bool failed = r->secondMiss && elapsedMs(now,r->secondMiss) <= 30000;
    if (!ready || !(restored || failed) ||
        (r->lastReset && elapsedMs(now,r->lastReset) < 300000)) return RecoveryWait;
    r->lastReset = now;
    r->firstMiss = r->secondMiss = 0;
    r->restoredAppPending = false;
    return restored ? RecoveryAppLink : RecoveryStartLink;
}

// Track non-dictation use separately from Hex and its audio teardown.
typedef struct { uint64_t opened, released; bool armed; } SharedMic;
static bool sharedMicStep(SharedMic *s, uint64_t now, bool external, bool dictating,
                          bool idle, bool ready) {
    if (dictating) { *s=(SharedMic){0}; return false; }
    if (external) {
        if (!s->opened) s->opened=now;
        if (elapsedMs(now,s->opened)>=750) s->armed=true;
        s->released=0;
        return false;
    }
    s->opened=0;
    if (!s->armed) return false;
    if (!idle) { s->released=0; return false; }
    if (!s->released) s->released=now;
    if (!ready || elapsedMs(now,s->released)<4000) return false;
    *s=(SharedMic){0};
    return true;
}

// A locally started pendant session ended through a different control.
// Only refresh once, while idle. Any subsequent activity cancels this work.
typedef struct { bool fromButton; uint64_t ended; } ManualFinish;
static bool finishStep(ManualFinish *f,uint64_t now,bool manual,bool busy,bool ready) {
    if (manual && f->fromButton) {
        f->ended=now;
        f->fromButton=false;
    }
    if (!f->ended) return false;
    uint64_t age=elapsedMs(now,f->ended);
    if (busy || age>12000) { f->ended=0; return false; }
    if (!ready || age<4000) return false;
    f->ended=0;
    return true;
}
// Track the recording that actually received STOP independently of the
// short CoreAudio teardown grace. Never extend the input gating interval.
static bool consumeLocalFinish(uint64_t *sent,uint64_t now,bool ended) {
    if (!*sent) return false;
    bool recent=now>=*sent && now-*sent<=5000;
    if (ended || !recent) *sent=0;
    return ended && recent;
}

// A fresh, solicited reply can spare one disruptive reconnect. It cannot
// prove the touch sensor works. Two T3 sessions without a gesture rearm it.
static bool keepT3Link(bool *unproven,uint64_t released,uint64_t tx,uint64_t ack) {
    bool keep=!*unproven && released && tx>=released && ack>=tx;
    *unproven=keep;
    return keep;
}
static bool refreshInheritedLink(uint64_t *since, uint64_t now, uint64_t idleSince,
                                 bool ready, bool proven) {
    if (!*since) return false;
    if (proven || elapsedMs(now,*since) > 60000) { *since=0; return false; }
    if (!ready || !idleSince || elapsedMs(now,idleSince)<6000) return false;
    *since=0;
    return true;
}

@implementation SoundcorePendantController {
    DictationRecovery _recovery;
    uint64_t _lastAppCheck, _inheritedLinkAt;
    SharedMic _shared;
    ManualFinish _manual;
    uint64_t _localStopSent;
    bool _unprovenT3;
    bool _tapDuringSharedUse, _t3OnlySession;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _rxBuf = [NSMutableData data];
        _txQueue = [NSMutableArray array];
        _lastMode = -1;
        _lastMicOn = -1;
        _lastHfp = -1;
        _lastSpp = -1;
        _lastSco = -1;
        _lastBat = -1;
        _lastCaseBat = -1;
    }
    return self;
}

- (void)start {
    // A new RFCOMM session on an inherited Bluetooth connection can ACK
    // every check but never deliver gestures. Only consider it at startup.
    _inheritedLinkAt = [[self findSoundcoreDevice] isConnected] ? nowMs() : 0;
    self.connectNotif = [IOBluetoothDevice registerForConnectNotifications:self selector:@selector(btDeviceConnected:device:)];
    NSNotificationCenter *wsnc = [[NSWorkspace sharedWorkspace] notificationCenter];
    [wsnc addObserver:self selector:@selector(onSystemWillSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [wsnc addObserver:self selector:@selector(onSystemOrDisplayWake:) name:NSWorkspaceDidWakeNotification object:nil];
    [wsnc addObserver:self selector:@selector(onSystemOrDisplayWake:) name:NSWorkspaceScreensDidWakeNotification object:nil];
    [wsnc addObserver:self selector:@selector(onSystemOrDisplayWake:) name:NSWorkspaceSessionDidBecomeActiveNotification object:nil];
    self.tickTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 target:self selector:@selector(onTick) userInfo:nil repeats:YES];
    [self ensureConnected];
}

- (void)stop {
    self.coreAudioDisappearGen++;
    [self.tickTimer invalidate]; self.tickTimer = nil;
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    [self.connectNotif unregister]; self.connectNotif = nil;
    [self.disconnectNotif unregister]; self.disconnectNotif = nil;
    [self resetChannelStateAndClose];
}

- (void)resetChannelStateAndClose {
    gPendingStopEcho = false;
    gPendingStopEchoArmedAtMs = 0; gSharedStartSent=0;
    IOBluetoothRFCOMMChannel *ch = self.channel;
    self.channel = nil;
    self.pendingReopenReason = nil;
    self.partialFrameMs = 0;
    self.lastRxMs = 0;
    atomic_store(&gPendantLastReplyUnix, 0);
    self.open = NO;
    self.opening = NO;
    self.pendingInitialDeviceInfo = NO;
    self.deviceInfoPending = NO;
    self.deviceInfoReady = NO;
    self.deviceInfoRetries = 0;
    self.hbWindowActive = NO;
    self.hbWindowStartMs = 0;
    self.lastHeartbeatTxMs = 0;
    self.lastHeartbeatAckMs = 0;
    self.firstHeartbeatAcked = NO;
    self.missedHeartbeats = 0;
    self.txInFlight = NO;
    self.txDrainScheduled = NO;
    self.txInFlightTag = nil;
    [self.txQueue removeAllObjects];
    self.rxBuf.length = 0;
    if (ch) {
        [ch setDelegate:nil];
        if (ch.isOpen) [ch closeChannel];
    }
}

- (void)recordRfcommOpenFailure:(const char *)reason status:(IOReturn)err {
    self.rfcommOpenFailures++;
    uint32_t failures = self.rfcommOpenFailures;
    uint64_t delayMs = 30000ULL;
    switch (failures) {
        case 1: delayMs = 2000ULL; break;
        case 2: delayMs = 5000ULL; break;
        case 3: delayMs = 10000ULL; break;
        case 4: delayMs = 20000ULL; break;
        default: delayMs = 30000ULL; break;
    }
    self.nextReconnectAllowedMs = nowMs() + delayMs;

    bool contention = false;
    pthread_mutex_lock(&gStateLock);
    gRfcommOpenFailures = failures;
    contention = (!gRfcommConnected && failures >= 2U);
    gRfcommContention = contention;
    writeStatusFileLocked();
    pthread_mutex_unlock(&gStateLock);

    if (contention) {
        logMsg("RFCOMM CH 12 open failed (%s, status=0x%08x, failures=%u) — possible RFCOMM CH 12 contention; next retry in %.1fs",
               reason ? reason : "error", (unsigned)err, (unsigned)failures, (double)delayMs / 1000.0);
    } else {
        logMsg("RFCOMM CH 12 open failed (%s, status=0x%08x, failures=%u); next retry in %.1fs",
               reason ? reason : "error", (unsigned)err, (unsigned)failures, (double)delayMs / 1000.0);
    }
}

- (void)resetRfcommOpenBackoff {
    self.rfcommOpenFailures = 0;
    self.nextReconnectAllowedMs = 0;
    pthread_mutex_lock(&gStateLock);
    bool changed = (gRfcommOpenFailures != 0U || gRfcommContention);
    gRfcommOpenFailures = 0U;
    gRfcommContention = false;
    if (changed) {
        writeStatusFileLocked();
    }
    pthread_mutex_unlock(&gStateLock);
}

- (BOOL)isBridgeInternalBusy {
    uint64_t now = nowMs();
    pthread_mutex_lock(&gStateLock);
    bool busy = (gStreaming || gCaptureStartDeferred || gClientOtherCapture || shouldCaptureLocked() ||
                 isPcBusyLocked(now) ||
                 (now < gMacStartPendingUntil) || gMacStartDeferred);
    pthread_mutex_unlock(&gStateLock);
    return busy ? YES : NO;
}

- (BOOL)isBridgeBusy {
    if ([self isBridgeInternalBusy]) return YES;
    AudioProcessSnapshot snap = queryAudioProcessSnapshot();
    return (snap.typelessRunning || snap.otherExternalRunning) ? YES : NO;
}

// Mirrors official Typeless DOwiQBqL.mjs lc(): pause & clear heartbeat window during audio/recording
- (void)pauseHeartbeatWindow:(const char *)reason {
    BOOL wasActive = self.hbWindowActive;
    self.hbWindowActive = NO;
    self.hbWindowStartMs = 0;
    self.lastHeartbeatTxMs = 0;
    self.missedHeartbeats = 0;
    if (wasActive) {
        logMsg("Pausing 15-min RFCOMM heartbeat window (%s)", reason ? reason : "busy");
        pthread_mutex_lock(&gStateLock);
        gPendantHbWindowActive = false;
        writeStatusFileLocked();
        pthread_mutex_unlock(&gStateLock);
    }
}

// Mirrors official Typeless DOwiQBqL.mjs Fn(): start 15-min (cc=900s) post-dictation heartbeat window (sc=3s)
- (void)startHeartbeatWindow:(const char *)reason {
    if (!self.open || !self.deviceInfoReady || self.systemSleeping || [self isBridgeBusy]) return;
    pthread_mutex_lock(&gStateLock);
    bool coreAudioOnline = (gCachedSoundcoreDev != kAudioObjectUnknown);
    pthread_mutex_unlock(&gStateLock);
    if (!coreAudioOnline) return;
    BOOL wasActive = self.hbWindowActive;
    self.hbWindowActive = YES;
    self.hbWindowStartMs = nowMs();
    self.lastHeartbeatTxMs = 0; // First heartbeat fires 3s after stop (now - (ze ?? Ue) >= 3000)
    self.missedHeartbeats = 0;
    if (!wasActive) {
        logMsg("Starting 15-min post-dictation RFCOMM heartbeat window (3s interval, trigger=%s)",
               reason ? reason : "dictation_stopped");
        pthread_mutex_lock(&gStateLock);
        gPendantHbWindowActive = true;
        writeStatusFileLocked();
        pthread_mutex_unlock(&gStateLock);
    }
}

- (void)onDictationStarted {
    self.wasBusy = YES;
    [self pauseHeartbeatWindow:"dictation_started"];
}

- (void)onDictationStopped {
    if (![self isBridgeBusy]) {
        self.wasBusy = NO;
        [self startHeartbeatWindow:"dictation_stopped"];
    }
}

- (void)onSystemWillSleep:(NSNotification *)note {
    _shared=(SharedMic){0};
    self.systemSleeping = YES;
    self.hbWindowActive = NO;
    self.hbWindowStartMs = 0;
    self.lastHeartbeatTxMs = 0;
    self.missedHeartbeats = 0;
    self.deviceInfoPending = NO;
    self.rxBuf.length = 0;
    self.partialFrameMs = 0;
    self.trayRefreshGen = 0;
    self.pendingReopenReason = nil;
    // Don't deliver work queued for a different session on wake.
    [self.txQueue removeAllObjects];
    if (self.opening) {
        logMsg("Workspace event: %s (cancelling in-flight RFCOMM open before system sleep)",
               note.name.UTF8String ?: "sleep");
        [self resetChannelStateAndClose];
    } else {
        logMsg("Workspace event: %s (pausing RFCOMM heartbeats during system sleep)",
               note.name.UTF8String ?: "sleep");
    }
    [self resetRfcommOpenBackoff];
    pthread_mutex_lock(&gStateLock);
    gPendantSystemSleeping = true;
    gPendantHbWindowActive = false;
    writeStatusFileLocked();
    pthread_mutex_unlock(&gStateLock);
}

- (void)onSystemOrDisplayWake:(NSNotification *)note {
    BOOL wasSleeping = self.systemSleeping;
    self.systemSleeping = NO;
    if (wasSleeping) self.lastAclUpMs = nowMs();   // treat post-sleep links as fresh: never enforce on a pre-sleep HFP loss
    logMsg("Workspace event: %s (wasSleeping=%d rfcomm_open=%d)",
           note.name.UTF8String ?: "wake",
           wasSleeping ? 1 : 0,
           self.open ? 1 : 0);
    pthread_mutex_lock(&gStateLock);
    gPendantSystemSleeping = false;
    writeStatusFileLocked();
    pthread_mutex_unlock(&gStateLock);

    // Re-enforce Mac DefaultInput policy (AirPods btfo=1/tsco guard or soundcore Work) on every wake.
    enforceDefaultInputPolicyAsync("workspace_wake");

    if (self.open && (!self.channel || !self.channel.isOpen || !self.device || !self.device.isConnected)) {
        logMsg("Workspace wake detected silently dead RFCOMM link (channel=%d chOpen=%d dev=%d devConn=%d); resetting and reconnecting",
               self.channel ? 1 : 0,
               (self.channel && self.channel.isOpen) ? 1 : 0,
               self.device ? 1 : 0,
               (self.device && self.device.isConnected) ? 1 : 0);
        [self.disconnectNotif unregister];
        self.disconnectNotif = nil;
        [self resetChannelStateAndClose];
        gPendingStopEcho = false;
        gPendingStopEchoArmedAtMs = 0; gSharedStartSent=0;
        [self resetRfcommOpenBackoff];
        pthread_mutex_lock(&gStateLock);
        gRfcommConnected = false;
        gPendantHbWindowActive = false;
        gPendantFirstHbAcked = false;
        clearPendantMetadataLocked();
        writeStatusFileLocked();
        pthread_mutex_unlock(&gStateLock);
        if (!self.opening && !self.reconnectPending && !self.reopenScheduled && !self.hardReestablishInProgress) {
            [self ensureConnected];
        }
        return;
    }

    if (!self.open) {
        self.nextReconnectAllowedMs = 0;
        if (!self.opening && !self.reconnectPending && !self.reopenScheduled && !self.hardReestablishInProgress) {
            [self ensureConnected];
        }
        return;
    }
    // Only send getDeviceInfo if we haven't completed initial readiness yet (or woke from actual system sleep),
    // and NEVER while audio/SCO is active or CoreAudio HFP is offline. Routine display wake sends zero unsolicited RFCOMM frames.
    pthread_mutex_lock(&gStateLock);
    bool coreAudioOnline = (gCachedSoundcoreDev != kAudioObjectUnknown);
    pthread_mutex_unlock(&gStateLock);
    if (coreAudioOnline && (!self.deviceInfoReady || wasSleeping) && !self.deviceInfoPending) {
        if ([self isBridgeBusy]) {
            if (!self.deviceInfoReady) self.pendingInitialDeviceInfo = YES;
        } else {
            [self startDeviceInfoProbe];
        }
    }
}

- (void)onCoreAudioSoundcoreDisappeared {
    uint64_t gen = ++self.coreAudioDisappearGen;
    const uint64_t lossMs = nowMs();
    // HFP loss caused by our own closeConnection (re-arm in progress) must never trigger the ACL-release enforcement.
    const BOOL causedByRearm = self.hardReestablishInProgress;
    // A queued automatic re-arm is stale once HFP is gone (manual SIGUSR2 requests stay queued).
    if (self.pendingHardRearmReason && ![self.pendingHardRearmReason isEqualToString:@"sigusr2_manual"]) {
        self.pendingHardRearmReason = nil;
    }
    BOOL wasHbActive = self.hbWindowActive;
    self.hbWindowActive = NO;
    self.hbWindowStartMs = 0;
    self.lastHeartbeatTxMs = 0;
    self.missedHeartbeats = 0;
    self.deviceInfoPending = NO;
    self.deviceInfoRetries = 0;
    self.pendingInitialDeviceInfo = NO;
    self.wasBusy = NO;

    pthread_mutex_lock(&gStateLock);
    bool statusChanged = gPendantHbWindowActive;
    gPendantHbWindowActive = false;
    if (statusChanged) {
        writeStatusFileLocked();
    }
    pthread_mutex_unlock(&gStateLock);

    if (self.open || self.opening || wasHbActive) {
        logMsg("CoreAudio soundcore Work disappeared (rfcomm_open=%d opening=%d hb_active=%d) — paused heartbeats and armed 1.5s RFCOMM release timer",
               self.open ? 1 : 0, self.opening ? 1 : 0, wasHbActive ? 1 : 0);
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (self.coreAudioDisappearGen != gen) return;
        pthread_mutex_lock(&gStateLock);
        bool stillOffline = (gCachedSoundcoreDev == kAudioObjectUnknown);
        pthread_mutex_unlock(&gStateLock);
        if (!stillOffline) return;

        if (self.open || self.opening) {
            logMsg("CoreAudio soundcore Work offline >1.5s (HFP disconnected) — closing RFCOMM CH 12 cleanly so Bluetooth ACL can release");
            [self.disconnectNotif unregister];
            self.disconnectNotif = nil;
            [self resetChannelStateAndClose];
            [self resetRfcommOpenBackoff];
            self.consecutiveFailures = 0;
            self.pendingReopenReason = nil;
            gPendingStopEcho = false;
            gPendingStopEchoArmedAtMs = 0; gSharedStartSent=0;
            pthread_mutex_lock(&gStateLock);
            gRfcommConnected = false;
            gPendantHbWindowActive = false;
            gPendantFirstHbAcked = false;
            clearPendantMetadataLocked();
            gPcStartPendingUntil = 0ULL;
            gPcStopGraceUntil = 0ULL;
            gMacStartPendingUntil = 0ULL;
            gMacCancelOnOpen = false;
            gMacStopGraceUntil = 0ULL;
            gPendingPendantStopSync = false;
            gNeedMacStopSync = false;
            cancelDeferredMacStartLocked("coreaudio_hfp_disconnected");
            gPendantCaptureOwned = false;
            cancelPrewarmTimerLocked();
            reconcileCaptureLocked("coreaudio_hfp_disconnected");
            writeStatusFileLocked();
            pthread_mutex_unlock(&gStateLock);
        }

        // Never leave the pendant on a live ACL without HFP. Give macOS 5 s more to drop the ACL on its own
        // now that RFCOMM CH 12 is released; if it is still up, force a baseband disconnect.
        if (causedByRearm) return;   // our own re-establish dropped HFP; it reconnects the link itself
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5000 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [self enforceAclReleaseAfterHfpLoss:gen lossMs:lossMs attempt:0];
        });
    });
}

// Called 6.5 s after CoreAudio lost soundcore Work (HFP gone) with RFCOMM already released by the bridge.
// If the SAME Bluetooth ACL is still connected, the pendant would sit in an HFP-less link that it never fully
// resets, which is what left double-tap dead on a previous build after a Control Center disconnect mid-call.
// It never touches an ACL that came up after the HFP loss (user clicked Connect, range loss, BT toggle, wake):
// that is a fresh link still setting up HFP.
- (void)enforceAclReleaseAfterHfpLoss:(uint64_t)gen lossMs:(uint64_t)lossMs attempt:(int)attempt {
    if (self.coreAudioDisappearGen != gen) return;          // HFP came back or a BT disconnect was handled
    if (self.lastAclUpMs != 0ULL && self.lastAclUpMs >= lossMs) return;   // fresh ACL since the HFP loss
    if (self.systemSleeping) return;                        // sleep tears the link down; wake bumps lastAclUpMs
    if (self.hardReestablishInProgress || self.aclReleaseInFlight) {
        if (attempt < 10) {                                 // postpone, don't give up
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2000 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                [self enforceAclReleaseAfterHfpLoss:gen lossMs:lossMs attempt:attempt + 1];
            });
        }
        return;
    }
    pthread_mutex_lock(&gStateLock);
    bool stillOffline = (gCachedSoundcoreDev == kAudioObjectUnknown);
    pthread_mutex_unlock(&gStateLock);
    if (!stillOffline) return;
    if (self.open || self.opening) return;                  // Something legitimately reopened RFCOMM
    IOBluetoothDevice *dev = [self findSoundcoreDevice];
    if (!dev || !dev.isConnected) return;                   // ACL already released cleanly

    self.hfpLostOnLiveAcl = YES;
    self.aclReleaseInFlight = YES;
    pthread_mutex_lock(&gStateLock);
    gHfpLostOnLiveAcl = true;
    writeStatusFileLocked();
    pthread_mutex_unlock(&gStateLock);
    logMsg("soundcore Work ACL still up %.1fs after HFP loss (same ACL, bridge holds no RFCOMM) — forcing baseband disconnect so the pendant fully resets its link",
           (double)elapsedMs(nowMs(), lossMs) / 1000.0);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        IOBluetoothDevice *d = [self findSoundcoreDevice];
        IOReturn r = kIOReturnSuccess;
        if (d && d.isConnected) r = [d closeConnection];
        // closeConnection returns before the baseband link is actually torn down (~150 ms observed);
        // poll up to 3 s before concluding the ACL is still up.
        BOOL stillUp = (d && d.isConnected) ? YES : NO;
        for (int i = 0; stillUp && i < 30; i++) {
            usleep(100 * 1000);
            stillUp = d.isConnected ? YES : NO;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.aclReleaseInFlight = NO;
            logMsg("closeConnection after HFP loss: 0x%08x (acl_still_up=%d)", (unsigned)r, stillUp ? 1 : 0);
            if (!stillUp) {
                // ACL is down: the hazard is gone; the next connect is a fresh link.
                self.hfpLostOnLiveAcl = NO;
                pthread_mutex_lock(&gStateLock);
                gHfpLostOnLiveAcl = false;
                gLinkSeenSinceUnix = 0;
                gTapsThisLink = 0;
                writeStatusFileLocked();
                pthread_mutex_unlock(&gStateLock);
            }
            // If the ACL is still up, hfpLostOnLiveAcl stays set so HFP coming back on this same ACL
            // triggers a full re-establish in onCoreAudioSoundcoreReappeared.
        });
    });
}

// Full Bluetooth link re-establish (RFCOMM close -> ACL closeConnection -> openConnection -> RFCOMM).
// Deferred while audio/dictation is active; rate-limited to once per 45 s unless forced.
- (void)requestHardRearm:(NSString *)reason force:(BOOL)force {
    if (self.hardReestablishInProgress) return;
    if (self.systemSleeping || [self isBridgeBusy]) {
        logMsg("Full Bluetooth re-arm (%s) deferred until audio/dictation is idle", reason.UTF8String ?: "rearm");
        self.pendingHardRearmReason = reason;
        return;
    }
    uint64_t now = nowMs();
    if (!force && self.lastHardReestablishMs != 0ULL && elapsedMs(now, self.lastHardReestablishMs) < 45000ULL) {
        logMsg("Full Bluetooth re-arm (%s) skipped: last re-establish %llums ago",
               reason.UTF8String ?: "rearm", (unsigned long long)elapsedMs(now, self.lastHardReestablishMs));
        return;
    }
    self.pendingHardRearmReason = nil;
    self.consecutiveFailures = 0;
    self.lastHardReestablishMs = now;
    [self forceCleanBluetoothRfcommReestablish:reason];
}

- (void)onCoreAudioSoundcoreReappeared {
    self.coreAudioDisappearGen++; // Cancel any pending 1.5s disappear timer
    if (self.hfpLostOnLiveAcl) {
        // HFP was re-added on an ACL that never dropped after HFP loss (the state that wedged double-tap).
        self.hfpLostOnLiveAcl = NO;
        pthread_mutex_lock(&gStateLock);
        gHfpLostOnLiveAcl = false;
        writeStatusFileLocked();
        pthread_mutex_unlock(&gStateLock);
        IOBluetoothDevice *dev = [self findSoundcoreDevice];
        if (dev && dev.isConnected && !self.hardReestablishInProgress) {
            logMsg("CoreAudio soundcore Work reappeared on an ACL that never dropped after HFP loss — forcing full Bluetooth link re-establish to re-arm double-tap");
            [self requestHardRearm:@"hfp_readded_on_live_acl" force:YES];
            return;
        }
    }
    if (self.open) {
        if ([self isBridgeBusy]) {
            logMsg("CoreAudio soundcore Work reappeared while RFCOMM open & bridge busy — deferring RFCOMM CH 12 refresh until idle");
            self.pendingReopenReason = @"coreaudio_reappeared";
        } else {
            logMsg("CoreAudio soundcore Work reappeared while RFCOMM still open — forcing RFCOMM CH 12 refresh");
            [self requestSoftReopen:@"coreaudio_reappeared"];
        }
        return;
    }
    [self resetRfcommOpenBackoff];
    if (!self.opening && !self.reconnectPending && !self.reopenScheduled && !self.hardReestablishInProgress) {
        self.reconnectPending = YES;
        logMsg("CoreAudio soundcore Work reappeared — scheduling RFCOMM CH 12 connect in 1.2s");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            self.reconnectPending = NO;
            [self ensureConnected];
        });
    }
}

- (void)btDeviceConnected:(IOBluetoothUserNotification *)notif device:(IOBluetoothDevice *)dev {
    (void)notif;
    if (!dev) return;
    NSString *addr = [[dev addressString] lowercaseString];
    if ([addr.uppercaseString isEqualToString:@"PENDANT-ADDRESS"] || [dev.name isEqualToString:@"soundcore Work"]) {
        [self resetRfcommOpenBackoff];
        // A fresh ACL came up: any "HFP lost on a live ACL" hazard is gone, and pending ACL-release
        // enforcement / automatic re-arms must not touch this new link.
        self.lastAclUpMs = nowMs();
        self.hfpLostOnLiveAcl = NO;
        if (self.pendingHardRearmReason && ![self.pendingHardRearmReason isEqualToString:@"sigusr2_manual"]) {
            self.pendingHardRearmReason = nil;
        }
        pthread_mutex_lock(&gStateLock);
        gHfpLostOnLiveAcl = false;
        gLinkSeenSinceUnix = (int64_t)time(NULL);
        gTapsThisLink = 0;
        writeStatusFileLocked();
        pthread_mutex_unlock(&gStateLock);
        if (self.open || self.opening || self.reconnectPending || self.reopenScheduled || self.hardReestablishInProgress) return;
        self.reconnectPending = YES;
        logMsg("Bluetooth device connected: %s (%s)", dev.name.UTF8String ?: "", addr.UTF8String ?: "");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            self.reconnectPending = NO;
            [self ensureConnected];
        });
    }
}

- (void)btDeviceDisconnected:(IOBluetoothUserNotification *)notif device:(IOBluetoothDevice *)dev {
    _shared=(SharedMic){0};
    (void)notif;
    self.coreAudioDisappearGen++;
    _inheritedLinkAt = 0;
    logMsg("Bluetooth device disconnected: %s", dev.name.UTF8String ?: "soundcore Work");
    [self.disconnectNotif unregister];
    self.disconnectNotif = nil;
    [self resetChannelStateAndClose];
    [self resetRfcommOpenBackoff];
    self.consecutiveFailures = 0;
    self.hfpLostOnLiveAcl = NO;
    if (self.pendingHardRearmReason && ![self.pendingHardRearmReason isEqualToString:@"sigusr2_manual"]) {
        self.pendingHardRearmReason = nil;
    }
    gPendingStopEcho = false;
    gPendingStopEchoArmedAtMs = 0; gSharedStartSent=0;
    pthread_mutex_lock(&gStateLock);
    gHfpLostOnLiveAcl = false;
    gLinkSeenSinceUnix = 0;
    gTapsThisLink = 0;
    gRfcommConnected = false;
    gPendantHbWindowActive = false;
    gPendantFirstHbAcked = false;
    clearPendantMetadataLocked();
    gPcStartPendingUntil = 0;
    gPcStopGraceUntil = 0;
    gMacStartPendingUntil = 0;
    gMacCancelOnOpen = false;
    gMacStopGraceUntil = 0;
    gPendingPendantStopSync = false;
    gNeedMacStopSync = false;
    cancelDeferredMacStartLocked("bt_disconnected");
    gPendantCaptureOwned = false;
    cancelPrewarmTimerLocked();
    reconcileCaptureLocked("bt_disconnected");
    writeStatusFileLocked();
    pthread_mutex_unlock(&gStateLock);
}

- (IOBluetoothDevice *)findSoundcoreDevice {
    IOBluetoothDevice *dev = [IOBluetoothDevice deviceWithAddressString:@"PENDANT-ADDRESS"];
    if (dev) return dev;
    for (IOBluetoothDevice *d in [IOBluetoothDevice pairedDevices]) {
        if ([d.name isEqualToString:@"soundcore Work"]) return d;
    }
    return nil;
}

- (BluetoothRFCOMMChannelID)resolveRfcommChannelId:(IOBluetoothDevice *)dev {
    for (IOBluetoothSDPServiceRecord *svc in dev.services) {
        BluetoothRFCOMMChannelID cid = 0;
        if ([svc getRFCOMMChannelID:&cid] == kIOReturnSuccess) {
            NSString *name = svc.getServiceName ?: @"";
            if ([name localizedCaseInsensitiveContainsString:@"TOTA"]) {
                return cid;
            }
        }
    }
    return 12; // Verified soundcore Work D3200 TOTA SPP channel
}

- (void)ensureConnected {
    if (self.systemSleeping || self.open || self.opening || self.reconnectPending || self.reopenScheduled || self.hardReestablishInProgress) return;
    bool coreAudioOnline = false;
    pthread_mutex_lock(&gStateLock);
    coreAudioOnline = (gCachedSoundcoreDev != kAudioObjectUnknown);
    pthread_mutex_unlock(&gStateLock);
    if (!coreAudioOnline) return;
    CBManagerAuthorization btAuth = (CBManagerAuthorization)atomic_load_explicit(&gCachedBtAuth, memory_order_acquire);
    if (btAuth == CBManagerAuthorizationDenied || btAuth == CBManagerAuthorizationRestricted) {
        return;
    }
    IOBluetoothDevice *dev = [self findSoundcoreDevice];
    if (!dev || !dev.isConnected) return;

    BluetoothRFCOMMChannelID cid = [self resolveRfcommChannelId:dev];
    self.device = dev;
    self.opening = YES;
    IOBluetoothRFCOMMChannel *ch = nil;
    IOReturn r = [dev openRFCOMMChannelAsync:&ch withChannelID:cid delegate:self];
    if (r != kIOReturnSuccess || !ch) {
        self.opening = NO;
        if (dev.isConnected) {
            [self recordRfcommOpenFailure:"open_async_failed" status:r];
        } else {
            logMsg("RFCOMM openRFCOMMChannelAsync(ch=%u) failed (device disconnected): 0x%08x", (unsigned)cid, (unsigned)r);
        }
        return;
    }
    self.channel = ch;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.opening && !self.open && self.channel == ch) {
            self.opening = NO;
            self.channel = nil;
            [ch setDelegate:nil];
            [ch closeChannel];
            if (self.device && self.device.isConnected) {
                [self recordRfcommOpenFailure:"open_timeout" status:kIOReturnTimeout];
            } else {
                logMsg("RFCOMM open timed out (device disconnected); resetting");
            }
        }
    });
}

// Serialized FIFO RFCOMM TX queue with 120 ms inter-frame gap so soundcore Work D3200
// firmware NEVER receives two frames back-to-back in a single baseband/RFCOMM write.
// IMPORTANT: IOBluetooth writeAsync requires heap buffer alive until rfcommChannelWriteComplete!
- (void)enqueueFrame:(const uint8_t *)bytes length:(size_t)len tag:(NSString *)tag {
    if (!self.open || !self.channel || !bytes || len == 0 || len > 128) return;
    if ([tag isEqualToString:@"heartbeat"]) {
        for (SoundcoreTxItem *item in self.txQueue) {
            if ([item.tag isEqualToString:@"heartbeat"]) return; // coalesce duplicate queued heartbeat
        }
    }
    SoundcoreTxItem *item = [SoundcoreTxItem new];
    item.data = [NSData dataWithBytes:bytes length:len];
    item.tag = tag ?: @"frame";
    [self.txQueue addObject:item];
    [self pumpTxQueue];
}

- (void)pumpTxQueue {
    if (self.systemSleeping || !self.open || !self.channel || self.txInFlight || self.txQueue.count == 0) return;

    static const uint64_t kInterFrameGapMs = 120ULL;
    uint64_t now = nowMs();
    if (self.lastTxCompleteMs > 0ULL && elapsedMs(now, self.lastTxCompleteMs) < kInterFrameGapMs) {
        if (!self.txDrainScheduled) {
            self.txDrainScheduled = YES;
            uint64_t waitMs = kInterFrameGapMs - elapsedMs(now, self.lastTxCompleteMs);
            if (waitMs == 0ULL) waitMs = 1ULL;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitMs * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                               self.txDrainScheduled = NO;
                               [self pumpTxQueue];
                           });
        }
        return;
    }

    SoundcoreTxItem *item = self.txQueue.firstObject;
    [self.txQueue removeObjectAtIndex:0];
    // Defense-in-depth: never transmit heartbeat or getDeviceInfo if audio/SCO became active while queued
    BOOL heartbeat = [item.tag isEqualToString:@"heartbeat"];
    BOOL info = [item.tag isEqualToString:@"getDeviceInfo"];
    if (heartbeat || info) {
        pthread_mutex_lock(&gStateLock);
        bool online = gCachedSoundcoreDev != kAudioObjectUnknown && !gShuttingDown;
        pthread_mutex_unlock(&gStateLock);
        if (!online || (info && !self.deviceInfoPending) || [self isBridgeBusy]) {
            if (info && self.deviceInfoPending) {
                self.deviceInfoPending = NO;
                self.pendingInitialDeviceInfo = !self.deviceInfoReady;
            }
            if (self.txQueue.count > 0) [self pumpTxQueue];
            return;
        }
    }
    if ([item.tag isEqualToString:@"sharedStart"]) {
        AudioProcessSnapshot live=queryAudioProcessSnapshot();
        if (!live.t3Input || live.unrelatedInput || !live.soundcoreRunning) {
            [self pumpTxQueue]; return;
        }
    }
    // Defense-in-depth: never transmit stopDictation while AUHAL is streaming
    if ([item.tag isEqualToString:@"stopDictation"]) {
        pthread_mutex_lock(&gStateLock);
        bool streamingNow = gStreaming;
        if (streamingNow) gPendingPendantStopSync = true;
        pthread_mutex_unlock(&gStateLock);
        if (streamingNow) {
            logMsg("Deferred queued stopDictation because AUHAL is streaming");
            if (self.txQueue.count > 0) [self pumpTxQueue];
            return;
        }
    }
    size_t len = item.data.length;
    uint8_t *heapBuf = (uint8_t *)malloc(len);
    if (!heapBuf) return;
    memcpy(heapBuf, item.data.bytes, len);

    self.txInFlight = YES;
    self.txInFlightTag = item.tag;
    self.txInFlightStartMs = now;
    IOReturn r = [self.channel writeAsync:heapBuf length:(UInt16)len refcon:heapBuf];
    if (r != kIOReturnSuccess) {
        free(heapBuf);
        self.txInFlight = NO;
        logMsg("RFCOMM writeAsync(%s) failed: 0x%08x; triggering recovery",
               item.tag.UTF8String ?: "frame", (unsigned)r);
        [self handleRfcommFailure:@"write_async_failed"];
    } else if (heartbeat) {
        // Only a heartbeat that actually left the queue needs an acknowledgement.
        self.lastHeartbeatTxMs = nowMs();
        self.missedHeartbeats++;
        if (!self.hbWindowActive) atomic_fetch_add(&gPendantIdleChecks, 1);
    } else if ([item.tag isEqualToString:@"sharedStart"]) {
        gPendingStopEcho=false;
        gSharedStartSent=nowMs();
        logMsg("Shared T3 input: sent pendant start after physical off event");
    } else if ([item.tag isEqualToString:@"stopDictation"]) {
        // Arm only on successful dispatch, never at queue time.
        gPendingStopEcho = true;
        gPendingStopEchoArmedAtMs = nowMs();
        logMsg("Dispatched stopDictation on RFCOMM (one-shot guard %dms, 00 only)", kStopReplyWindowMs);
    }
}

- (void)rfcommChannelWriteComplete:(IOBluetoothRFCOMMChannel *)ch refcon:(void *)refcon status:(IOReturn)error {
    if (refcon) free(refcon);
    if (ch != self.channel) return;
    NSString *tag = self.txInFlightTag ?: @"frame";
    self.txInFlight = NO;
    self.txInFlightTag = nil;
    self.lastTxCompleteMs = nowMs();
    if (error != kIOReturnSuccess) {
        logMsg("RFCOMM writeComplete(%s) error: 0x%08x; triggering recovery",
               tag.UTF8String ?: "frame", (unsigned)error);
        [self handleRfcommFailure:@"write_complete_error"];
        return;
    }
    if ([self.pendingReopenReason isEqualToString:@"write_timeout"])
        self.pendingReopenReason = nil;
    [self pumpTxQueue];
}

- (void)sendGetDeviceInfoFrame {
    if (!self.open || !self.channel || [self isBridgeBusy]) return;
    self.lastDeviceInfoTxMs = nowMs();
    static const uint8_t getInfo[] = {0x55, 0xbb, 0x00, 0x01, 0x01, 0x08, 0x00, 0x1a};
    [self enqueueFrame:getInfo length:sizeof(getInfo) tag:@"getDeviceInfo"];
}

- (void)startDeviceInfoProbe {
    if (!self.open || !self.channel || self.systemSleeping || self.deviceInfoPending) return;
    if ([self isBridgeBusy]) {
        if (!self.deviceInfoReady) self.pendingInitialDeviceInfo = YES;
        return;
    }
    self.deviceInfoPending = YES;
    self.deviceInfoRetries = 0;
    self.deviceInfoProbeStartMs = nowMs();
    [self sendGetDeviceInfoFrame];
}

- (void)sendHeartbeatNow {
    if (!self.open || !self.channel || self.systemSleeping || [self isBridgeBusy]) return;
    static const uint8_t hb[] = {0x55, 0xbb, 0x00, 0x01, 0x03, 0x08, 0x00, 0x1c};
    [self enqueueFrame:hb length:sizeof(hb) tag:@"heartbeat"];
}

- (void)handleRfcommFailure:(NSString *)reason {
    // Count once per failed channel. One expired probe used to run through
    // the failure budget in three timer ticks while a soft reopen was throttled.
    if (!self.open || self.reopenScheduled || self.hardReestablishInProgress || self.pendingReopenReason) return;
    self.deviceInfoPending = NO;
    uint64_t now = nowMs();
    if (self.systemSleeping || [self isBridgeBusy] ||
        (self.lastReopenMs && elapsedMs(now, self.lastReopenMs) < kSoftReopenBackoffMs)) {
        self.pendingReopenReason = reason;
        return;
    }
    self.consecutiveFailures++;
    // If RFCOMM CH 12 stayed unresponsive across 2 consecutive soft-reopens, escalate
    // to a clean IOBluetoothDevice SDP refresh + ACL/RFCOMM re-establish (rate-limited).
    if (self.consecutiveFailures >= 3 &&
        (self.lastHardReestablishMs == 0ULL || elapsedMs(now, self.lastHardReestablishMs) >= 45000ULL)) {
        self.consecutiveFailures = 0;
        self.lastHardReestablishMs = now;
        [self forceCleanBluetoothRfcommReestablish:reason];
        return;
    }
    if (![self requestSoftReopen:reason]) self.consecutiveFailures--;
}

- (void)forceCleanBluetoothRfcommReestablish:(NSString *)reason {
    self.hardReestablishInProgress = YES;
    self.pendingReopenReason = nil;
    self.lastReopenMs = nowMs();
    gPendingStopEcho = false;
    gPendingStopEchoArmedAtMs = 0; gSharedStartSent=0;

    logMsg("Forcing full Bluetooth link re-establish (%s): RFCOMM close -> ACL closeConnection -> openConnection -> RFCOMM CH 12",
           reason.UTF8String ?: "unresponsive");

    [self resetChannelStateAndClose];

    pthread_mutex_lock(&gStateLock);
    gRfcommConnected = false;
    gPendantHbWindowActive = false;
    gPendantFirstHbAcked = false;
    gRfcommReopens++;
    gHardReestablishes++;
    snprintf(gLastRfcommReopenReason, sizeof(gLastRfcommReopenReason), "reestablish:%s", reason.UTF8String ?: "health");
    snprintf(gLastHardReestablishReason, sizeof(gLastHardReestablishReason), "%s", reason.UTF8String ?: "health");
    writeStatusFileLocked();
    pthread_mutex_unlock(&gStateLock);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        IOBluetoothDevice *dev = [self findSoundcoreDevice];
        if (dev && dev.isConnected) {
            IOReturn cr = [dev closeConnection];
            BOOL stillUp = dev.isConnected ? YES : NO;
            for (int i = 0; stillUp && i < 15; i++) {   // teardown is asynchronous (~150 ms observed)
                usleep(100 * 1000);
                stillUp = dev.isConnected ? YES : NO;
            }
            logMsg("IOBluetoothDevice closeConnection for re-establish: 0x%08x (acl_still_up=%d)",
                   (unsigned)cr, stillUp ? 1 : 0);
            if (!stillUp) {
                pthread_mutex_lock(&gStateLock);
                gLinkSeenSinceUnix = 0;
                gTapsThisLink = 0;
                pthread_mutex_unlock(&gStateLock);
            }
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1800 * NSEC_PER_MSEC),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            IOBluetoothDevice *d = [self findSoundcoreDevice];
            if (d && !d.isConnected) {
                IOReturn r = [d openConnection];
                logMsg("IOBluetoothDevice openConnection after re-establish: 0x%08x (connected=%d)",
                       (unsigned)r, d.isConnected ? 1 : 0);
                if (d.isConnected) {
                    pthread_mutex_lock(&gStateLock);
                    gLinkSeenSinceUnix = (int64_t)time(NULL);
                    gTapsThisLink = 0;
                    pthread_mutex_unlock(&gStateLock);
                }
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1200 * NSEC_PER_MSEC),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                IOBluetoothDevice *d2 = [self findSoundcoreDevice];
                if (d2 && d2.isConnected) {
                    (void)[d2 performSDPQuery:nil];
                }
                BOOL upNow = (d2 && d2.isConnected) ? YES : NO;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (upNow) self.lastAclUpMs = nowMs();   // the re-established link is a fresh ACL
                    self.hardReestablishInProgress = NO;
                    [self ensureConnected];
                });
            });
        });
    });
}

- (BOOL)requestSoftReopen:(NSString *)reason {
    BOOL fromTray = [reason isEqualToString:@"manual_finish"] || [reason isEqualToString:@"windows_tray"] || [reason isEqualToString:@"t3_mic_released"];
    if (self.systemSleeping || [self isBridgeBusy]) {
        if (!fromTray) self.pendingReopenReason = reason;
        return NO;
    }
    uint64_t now = nowMs();
    BOOL forced = [reason isEqualToString:@"sigusr1"] || [reason isEqualToString:@"coreaudio_reappeared"];
    if (self.reopenScheduled || self.hardReestablishInProgress) return NO;
    if (!forced && self.lastReopenMs && elapsedMs(now, self.lastReopenMs) < kSoftReopenBackoffMs) return NO;

    self.reopenScheduled = YES;
    self.pendingReopenReason = nil;
    self.lastReopenMs = now;
    gPendingStopEcho = false;
    gPendingStopEchoArmedAtMs = 0; gSharedStartSent=0;

    logMsg("Soft-reopening RFCOMM CH 12 (%s) without dropping TCP bridge", reason.UTF8String ?: "health");

    [self resetChannelStateAndClose];

    pthread_mutex_lock(&gStateLock);
    gRfcommConnected = false;
    gPendantHbWindowActive = false;
    gPendantFirstHbAcked = false;
    gRfcommReopens++;
    snprintf(gLastRfcommReopenReason, sizeof(gLastRfcommReopenReason), "%s", reason.UTF8String ?: "health");
    writeStatusFileLocked();
    pthread_mutex_unlock(&gStateLock);

    // Wait 800 ms so Bluetooth baseband completes RFCOMM CH 12 teardown cleanly
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 800 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        self.reopenScheduled = NO;
        [self ensureConnected];
    });
    return YES;
}

// The tray can refresh CH 12 only. Never queue a delayed disconnect for
// somebody who has since started recording or reconnected on a different PC.
- (void)refreshButtonForClient:(uint64_t)generation requestedAt:(uint64_t)requestedAt {
    uint64_t now = nowMs();
    pthread_mutex_lock(&gStateLock);
    BOOL current = gClientFd >= 0 && generation == gClientGen && !gShuttingDown;
    BOOL online = gCachedSoundcoreDev != kAudioObjectUnknown;
    BOOL pendingStop = gPendingPendantStopSync || gNeedMacStopSync ||
                       now < gPcStopGraceUntil || now < gMacStopGraceUntil;
    pthread_mutex_unlock(&gStateLock);
    if (!current) return;
    if (!online || elapsedMs(now, requestedAt) > 1500ULL || pendingStop ||
        !self.open || self.txInFlight || self.txQueue.count || self.pendingReopenReason ||
        self.pendingHardRearmReason || self.aclReleaseInFlight ||
        ![self requestSoftReopen:@"windows_tray"]) {
        reportButtonRefresh(generation, 0);
        return;
    }
    self.trayRefreshGen = generation;
    self.trayRefreshAtMs = now;
    reportButtonRefresh(generation, 1);
}

- (BOOL)recoverDictationAt:(uint64_t)now idle:(BOOL)idle {
    if (!idle || self.systemSleeping) {
        _recovery.idleSince = 0;
        return NO;
    }
    if (_lastAppCheck && elapsedMs(now,_lastAppCheck) < 2500) return NO;
    _lastAppCheck = now;
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"DisableDictationRecovery"]) return NO;
    NSString *bundle = @"anomaly.hex";
    BOOL running = NO;
    for (NSRunningApplication *app in [NSRunningApplication runningApplicationsWithBundleIdentifier:bundle])
        if (!app.terminated) { running = YES; break; }
    BOOL ready = self.open && self.deviceInfoReady && !self.txInFlight && !self.txQueue.count &&
        !self.deviceInfoPending && !self.pendingReopenReason && !self.pendingHardRearmReason &&
        !self.reopenScheduled && !self.aclReleaseInFlight && !self.hardReestablishInProgress &&
        (!self.lastHardReestablishMs || elapsedMs(now,self.lastHardReestablishMs) >= 45000);
    RecoveryStep step = recoveryStep(&_recovery, now, running, idle, ready);
    if (_inheritedLinkAt) {
        pthread_mutex_lock(&gStateLock);
        bool proven = gTapsThisLink != 0;
        pthread_mutex_unlock(&gStateLock);
        if (refreshInheritedLink(&_inheritedLinkAt,now,_recovery.idleSince,
              running && ready && step==RecoveryWait, proven || self.lastHardReestablishMs!=0)) {
            if (![self isBridgeBusy]) {
                [self requestHardRearm:@"inherited_link_startup" force:NO];
                return YES;
            }
        }
    }
    if (step == RecoveryLaunch) {
        NSURL *url = [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Applications/Hex.app"]];
        if (![[NSBundle bundleWithURL:url].bundleIdentifier isEqualToString:bundle]) {
            _recovery.restoredAppPending = false;
            logMsg("Recovery skipped: installed Hex app unavailable");
            return NO;
        }
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = NO;
        cfg.hides = YES;
        cfg.promptsUserIfNeeded = NO;
        logMsg("Recovery: Hex absent for 10s, opening in background");
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:cfg
            completionHandler:^(NSRunningApplication *app, NSError *error) {
                logMsg("Recovery: Hex launch pid=%d error=%ld", app.processIdentifier, (long)error.code);
            }];
    } else if (step == RecoveryAppLink || step == RecoveryStartLink) {
        if ([self isBridgeBusy]) return NO;
        [self requestHardRearm:(step == RecoveryAppLink ? @"typeless_restored" : @"mac_start_timeouts") force:NO];
        return YES;
    }
    return NO;
}

- (void)onTick {
    uint64_t now = nowMs();

    // 0. Keep Mac keyboard shortcut event tap armed whenever Accessibility is trusted (cached)
    if (!atomic_load_explicit(&gKeyboardTapActive, memory_order_acquire) &&
        atomic_load_explicit(&gCachedAxTrusted, memory_order_acquire)) {
        ensureKeyboardEventTapOnMain();
    }

    // 1. On-demand SIGUSR1 RFCOMM soft-reopen
    if (atomic_exchange(&gPendingSigUsr1Reopen, false)) {
        self.consecutiveFailures = 0;
        [self requestSoftReopen:@"sigusr1"];
        return;
    }

    // 1b. On-demand SIGUSR2 full Bluetooth link re-arm (ACL drop + reconnect; re-arms pendant double-tap)
    if (atomic_exchange(&gPendingSigUsr2Rearm, false)) {
        logMsg("SIGUSR2 received — manual full Bluetooth link re-arm requested");
        [self requestHardRearm:@"sigusr2_manual" force:YES];
        return;
    }

    // 2. Per-process CoreAudio inspection: distinguish Mac Typeless (Typeless Helper AudioService)
    //    from external non-Typeless audio/SCO (e.g. ChatGPT/Codex WebRTC, Teams, Zoom).
    AudioProcessSnapshot snap = queryAudioProcessSnapshot();
    now = nowMs();

    bool typelessJustStopped = (self.lastTypelessRunning && !snap.typelessRunning);
    self.lastTypelessRunning = snap.typelessRunning ? YES : NO;

    bool pcBusy = false;
    bool pcAudioDemand = false;
    bool macStartPending = false;
    bool streamingNow = false;
    bool captureDeferred = false;
    bool macStartDeferred = false;
    bool inMacStopGrace = false;
    bool coreAudioOnline = false;
    bool cancelConfirmedMacStart = false;
    bool missedStart = false, stopPending = false;
    bool triggerExternalTypelessStop = false;
    bool triggerPendingMacStopSync = false;
    bool statusDirty = false;

    pthread_mutex_lock(&gStateLock);
    coreAudioOnline = (gCachedSoundcoreDev != kAudioObjectUnknown);
    if (gObservedTypelessRunning != snap.typelessRunning) {
        gObservedTypelessRunning = snap.typelessRunning;
        statusDirty = true;
    }
    if (snap.typelessRunning) {
        if (gMacStartPendingUntil != 0ULL) {
            cancelConfirmedMacStart = gMacCancelOnOpen && now < gMacStartPendingUntil;
            if (cancelConfirmedMacStart) gMacStopGraceUntil = now + 700;
            cancelDeferredMacStartLocked("already_recording");
            gMacStartPendingUntil = 0ULL;
            gMacCancelOnOpen = false;
            statusDirty = true;
        }
    } else if (gMacStartPendingUntil != 0ULL && now >= gMacStartPendingUntil) {
        missedStart = !gMacCancelOnOpen && !gMacStartDeferred && !snap.otherExternalRunning;
        gMacStartPendingUntil = 0ULL;
        gMacCancelOnOpen = false;
        statusDirty = true;
    }
    if (gPcStartPendingUntil != 0ULL && now >= gPcStartPendingUntil) {
        gPcStartPendingUntil = 0ULL;
        statusDirty = true;
    }
    if (typelessJustStopped) {
        gLastTypelessStoppedAtMs = now;
    }

    streamingNow = gStreaming;
    captureDeferred = gCaptureStartDeferred;
    macStartDeferred = gMacStartDeferred;
    pcBusy = isPcBusyLocked(now);
    bool pcExternal = gClientOtherCapture;
    pcAudioDemand = gClientOtherCapture || shouldCaptureLocked();
    macStartPending = (now < gMacStartPendingUntil) || macStartDeferred;
    inMacStopGrace = (now < gMacStopGraceUntil);
    stopPending = gShuttingDown || gNeedMacStopSync || gPendingPendantStopSync ||
                  inMacStopGrace || now < gPcStopGraceUntil;

    // Drain deferred Mac STOP sync (when pendant STOP tap had inverted rawVal==0x01)
    if (gNeedMacStopSync && !snap.typelessRunning && !streamingNow && !macStartPending && !pcBusy) {
        if (typelessJustStopped || elapsedMs(now, gMacStopSyncArmedAtMs) >= 500ULL) {
            gNeedMacStopSync = false;
            triggerPendingMacStopSync = true;
        }
    }

    // Detect external Mac Typeless stop (UI/Esc/keyboard): typelessRunning 1->0 outside pendant STOP grace
    bool expectedFinish=consumeLocalFinish(&_localStopSent,now,typelessJustStopped);
    if (expectedFinish && !inMacStopGrace)
        logMsg("Delayed Hex finish matched pendant STOP; no extra stop needed");
    if (typelessJustStopped && !expectedFinish && !inMacStopGrace && !macStartPending && !pcBusy &&
        !streamingNow && !triggerPendingMacStopSync) {
        triggerExternalTypelessStop = true;
    }

    if (gExternalAudioActive != snap.otherExternalRunning) {
        gExternalAudioActive = snap.otherExternalRunning;
        statusDirty = true;
    }
    if (statusDirty) {
        writeStatusFileLocked();
    }
    pthread_mutex_unlock(&gStateLock);

    if (cancelConfirmedMacStart) {
        logMsg("Cancelling Mac dictation after confirmed microphone open");
        controlHex(NO);
    }

    if (snap.otherExternalRunning != (bool)self.lastExternalAudioActive) {
        self.lastExternalAudioActive = snap.otherExternalRunning ? YES : NO;
        if (snap.otherExternalRunning) {
            logMsg("External audio/SCO active on soundcore Work (%s) — gating all RFCOMM TX",
                   snap.otherProcessDesc[0] ? snap.otherProcessDesc : "external");
        } else {
            logMsg("External audio/SCO ended on soundcore Work");
        }
    }

    if (coreAudioOnline && !(snap.t3Input && snap.otherExternalRunning)) {
        if (triggerPendingMacStopSync) {
            logMsg("Mac Hex idle after inverted-bit STOP tap; syncing pendant stopDictation");
            [self sendStopDictation];
        } else if (triggerExternalTypelessStop) {
            logMsg("Hex input ended externally (UI/key); syncing pendant stopDictation");
            [self sendStopDictation];
        }
    }

    // Only external non-Typeless audio marks external_audio_active; both dictation and
    // external audio pause heartbeats & gate non-stop RFCOMM TX.
    BOOL dictationActive = (streamingNow || captureDeferred || pcBusy ||
                            snap.typelessRunning || macStartPending) ? YES : NO;
    BOOL busy = (dictationActive || pcAudioDemand || snap.otherExternalRunning) ? YES : NO;

    bool hexBusy = pcBusy || macStartPending || snap.typelessRunning ||
        typelessJustStopped || triggerExternalTypelessStop || triggerPendingMacStopSync;
    bool sharedCapture = pcExternal || (snap.otherExternalRunning && !streamingNow &&
        !captureDeferred && !stopPending);
    bool safe = coreAudioOnline && !busy && !stopPending && !snap.soundcoreRunning &&
        !self.systemSleeping && self.open && self.deviceInfoReady;
    if (sharedCapture) {
        if (!_shared.opened) _t3OnlySession=true;
        if (pcExternal || !snap.t3Input || snap.unrelatedInput) _t3OnlySession=false;
    }
    bool ready = safe && !self.txInFlight && !self.txQueue.count && !self.deviceInfoPending &&
        !self.pendingReopenReason && !self.pendingHardRearmReason && !self.reopenScheduled &&
        !self.aclReleaseInFlight && !self.hardReestablishInProgress &&
        (_t3OnlySession ? (!self.lastReopenMs || elapsedMs(now,self.lastReopenMs)>=kSoftReopenBackoffMs)
                        : (!self.lastHardReestablishMs || elapsedMs(now,self.lastHardReestablishMs)>=45000));
    if (!snap.otherExternalRunning && !pcExternal) _tapDuringSharedUse=false;
    // Heartbeats only prove the control channel. A real gesture during
    // shared capture cancels recovery until that session has released.
    bool wasArmed = _shared.armed;
    if (_tapDuringSharedUse) {
        _shared=(SharedMic){0};
        sharedCapture=false;
    }
    uint64_t releasedAt=_shared.released;
    if (sharedMicStep(&_shared,now,sharedCapture,hexBusy,safe,ready) &&
        ![self isBridgeBusy]) {
        if (_t3OnlySession && keepT3Link(&_unprovenT3,releasedAt,self.lastHeartbeatTxMs,self.lastHeartbeatAckMs))
            logMsg("Retaining responsive button link after T3 release; awaiting physical gesture");
        else if (_t3OnlySession) [self requestSoftReopen:@"t3_mic_released"];
        else [self requestHardRearm:@"shared_mic_released" force:NO];
        return;
    }
    if (!wasArmed && _shared.armed)
        logMsg("Shared mic active (%s); waiting for both machines to release it",pcExternal?"PC":"Mac");

    if (missedStart || !coreAudioOnline || self.systemSleeping || !self.open)
        _manual=(ManualFinish){0};
    if (finishStep(&_manual,now,triggerExternalTypelessStop,busy,
                   safe && !self.txInFlight && !self.txQueue.count && !self.deviceInfoPending &&
                   !self.pendingReopenReason && !self.pendingHardRearmReason &&
                   (!self.lastReopenMs || elapsedMs(now,self.lastReopenMs)>=kSoftReopenBackoffMs))
        && [self requestSoftReopen:@"manual_finish"]) return;
    if (missedStart) logMsg("Mac start expired without Hex capture");
    observeMacStart(&_recovery, now, snap.typelessRunning, missedStart);
    if ([self recoverDictationAt:now idle:coreAudioOnline && !busy && !stopPending &&
        !triggerPendingMacStopSync && !triggerExternalTypelessStop]) return;

    // 3. Pause RFCOMM traffic cleanly during actual macOS system sleep
    if (self.systemSleeping) {
        return;
    }

    // 4. Mirror official Typeless DOwiQBqL.mjs heartbeat window transitions:
    //    - lc(): while audio/dictation is active, pause & clear heartbeat window immediately
    //    - Fn(): when audio/dictation ends, start 15-minute (cc=900s) heartbeat window (sc=3s)
    //    - Never start heartbeats if CoreAudio HFP is offline (prevents zombie ACL on HFP disconnect)
    if (busy) {
        self.wasBusy = YES;
        if (self.hbWindowActive) {
            [self pauseHeartbeatWindow:(snap.otherExternalRunning ? "external_audio_active" : "dictation_active")];
        }
        self.missedHeartbeats = 0;
    } else if (self.wasBusy || triggerExternalTypelessStop || triggerPendingMacStopSync) {
        self.wasBusy = NO;
        if (coreAudioOnline && self.open && self.deviceInfoReady && !self.hbWindowActive) {
            [self startHeartbeatWindow:(triggerExternalTypelessStop ? "typeless_ended_externally" : "audio_stopped")];
            now = nowMs(); // Refresh monotonic now so a newly started 15-min window can NEVER expire in this tick
        }
    }

    // 5a. Drain any deferred full Bluetooth re-arm once audio/capture finishes
    if (self.pendingHardRearmReason != nil && !busy && !self.systemSleeping && !self.hardReestablishInProgress) {
        NSString *r = self.pendingHardRearmReason;
        self.pendingHardRearmReason = nil;
        BOOL manual = [r isEqualToString:@"sigusr2_manual"];
        IOBluetoothDevice *pd = [self findSoundcoreDevice];
        if (!manual && (!coreAudioOnline || !pd || !pd.isConnected)) {
            logMsg("Dropping deferred full Bluetooth re-arm (%s): pendant no longer connected", r.UTF8String ?: "rearm");
        } else {
            [self requestHardRearm:r force:YES];
            return;
        }
    }

    // 6. Reconnect with capped exponential backoff on RFCOMM open failures (5 s baseline poll when idle)
    if (!self.open) {
        if (coreAudioOnline &&
            !self.opening && !self.reconnectPending && !self.reopenScheduled && !self.hardReestablishInProgress &&
            now >= self.nextReconnectAllowedMs &&
            (self.rfcommOpenFailures > 0 || self.lastReconnectTryMs == 0ULL || elapsedMs(now, self.lastReconnectTryMs) >= 5000ULL)) {
            self.lastReconnectTryMs = now;
            [self ensureConnected];
        }
        return;
    }

    [self serviceButtonLinkAt:now online:coreAudioOnline busy:busy];
}

- (void)serviceButtonLinkAt:(uint64_t)now online:(BOOL)coreAudioOnline busy:(BOOL)busy {
    if (self.systemSleeping || !self.open || !coreAudioOnline) return;
    if (busy) {
        self.missedHeartbeats = 0;
        if (self.deviceInfoPending) {
            self.deviceInfoPending = NO;
            self.deviceInfoRetries = 0;
            if (!self.deviceInfoReady) {
                self.pendingInitialDeviceInfo = YES;
            }
        }
        return;
    }

    if (self.pendingReopenReason) {
        NSString *r = self.pendingReopenReason;
        BOOL manual = [r isEqualToString:@"coreaudio_reappeared"] || [r isEqualToString:@"sigusr1"];
        if (!manual && self.lastReopenMs && elapsedMs(now, self.lastReopenMs) < kSoftReopenBackoffMs) return;
        self.pendingReopenReason = nil;
        if (manual) [self requestSoftReopen:r];
        else [self handleRfcommFailure:r];
        return;
    }

    if (self.txInFlight && elapsedMs(now, self.txInFlightStartMs) >= 4000ULL) {
        logMsg("RFCOMM write(%s) hung (>4s); recovering", self.txInFlightTag.UTF8String ?: "frame");
        [self handleRfcommFailure:@"write_timeout"];
        return;
    }

    // Run deferred initial getDeviceInfo once audio/SCO returns to idle.
    if (self.pendingInitialDeviceInfo && !self.deviceInfoReady && !self.deviceInfoPending) {
        self.pendingInitialDeviceInfo = NO;
        [self startDeviceInfoProbe];
        return;
    }

    // Initial readiness, wake or verification after a gap in heartbeat replies.
    if (self.deviceInfoPending) {
        uint64_t probeElapsed = elapsedMs(now, self.deviceInfoProbeStartMs);
        if (probeElapsed >= 4500ULL) {
            logMsg("RFCOMM getDeviceInfo probe timed out (>4.5s after %u retries); recovering",
                   (unsigned)self.deviceInfoRetries);
            [self handleRfcommFailure:@"info_timeout"];
            return;
        }
        if (self.deviceInfoRetries < 2 && !self.txInFlight &&
            elapsedMs(now, self.lastDeviceInfoTxMs) >= 1500ULL) {
            self.deviceInfoRetries++;
            [self sendGetDeviceInfoFrame];
        }
        return; // Never send heartbeats on top of an in-flight getDeviceInfo probe
    }

    if (!self.deviceInfoReady || self.txInFlight || self.txQueue.count) return;
    if (self.hbWindowActive && elapsedMs(now, self.hbWindowStartMs) >= kWarmHeartbeatWindowMs) {
        // Keep any outstanding probe across the transition. An idle link
        // must still be checked even if there has never been a recording.
        self.hbWindowActive = NO;
        self.hbWindowStartMs = 0;
        logMsg("15-min post-dictation window ended, continuing 3s idle checks");
        pthread_mutex_lock(&gStateLock);
        gPendantHbWindowActive = false;
        writeStatusFileLocked();
        pthread_mutex_unlock(&gStateLock);
    }
    LinkCheck check = nextLinkCheck(now, self.hbWindowActive, self.hbWindowStartMs,
                                    self.lastRxMs, self.lastHeartbeatTxMs, self.missedHeartbeats);
    if (check == LinkWait) return;
    if (!self.channel.isOpen || !self.device.isConnected) {
        [self handleRfcommFailure:@"silent_channel_close"];
    } else if (check == LinkVerify) {
        logMsg("Three unanswered Soundcore heartbeats, checking device info before recovery");
        [self startDeviceInfoProbe];
    } else {
        [self sendHeartbeatNow];
    }
}

- (void)sendStopDictation {
    if (!self.open || !self.channel) return;
    pthread_mutex_lock(&gStateLock);
    bool streamingNow = gStreaming;
    if (streamingNow) {
        gPendingPendantStopSync = true;
    }
    pthread_mutex_unlock(&gStateLock);
    if (streamingNow) {
        logMsg("Deferring stopDictation while AUHAL is streaming (will transmit after AudioOutputUnitStop)");
        return;
    }
    static const uint8_t stopCmd[] = {0x55, 0xbb, 0x00, 0x02, 0x01, 0x09, 0x00, 0x00, 0x1c};
    logMsg("Queueing stopDictation -> soundcore Work pendant (echo guard arms on RFCOMM dispatch)");
    [self enqueueFrame:stopCmd length:sizeof(stopCmd) tag:@"stopDictation"];
}

- (void)rfcommChannelOpenComplete:(IOBluetoothRFCOMMChannel *)ch status:(IOReturn)error {
    if (ch != self.channel) return; // Ignore stale channel callbacks
    self.opening = NO;
    if (error != kIOReturnSuccess) {
        BluetoothRFCOMMChannelID cid = ch.getChannelID;
        self.channel = nil;
        [ch setDelegate:nil];
        if (self.device && self.device.isConnected) {
            [self recordRfcommOpenFailure:"open_complete_error" status:error];
        } else {
            logMsg("RFCOMM open complete failed (device disconnected): ch=%u status=0x%08x", (unsigned)cid, (unsigned)error);
        }
        return;
    }
    self.open = YES;
    self.lastRxMs = 0;
    self.deviceInfoPending = NO;
    self.partialFrameMs = 0;
    atomic_store(&gPendantLastReplyUnix, 0);
    self.hbWindowActive = NO;
    self.hbWindowStartMs = 0;
    self.lastHeartbeatTxMs = 0;
    self.lastHeartbeatAckMs = 0;
    self.lastTxCompleteMs = 0;
    self.txInFlight = NO;
    self.txDrainScheduled = NO;
    [self.txQueue removeAllObjects];
    self.missedHeartbeats = 0;
    self.pendingInitialDeviceInfo = NO;
    self.deviceInfoReady = NO;
    self.deviceInfoLoggedOnce = NO;
    self.firstHeartbeatAcked = NO;
    self.rxBuf.length = 0;

    [self.disconnectNotif unregister];
    self.disconnectNotif = [self.device registerForDisconnectNotification:self selector:@selector(btDeviceDisconnected:device:)];

    [self resetRfcommOpenBackoff];
    pthread_mutex_lock(&gStateLock);
    gRfcommConnected = true;
    gPendantHbWindowActive = false;
    gPendantFirstHbAcked = false;
    if (gLinkSeenSinceUnix == 0) gLinkSeenSinceUnix = (int64_t)time(NULL);
    writeStatusFileLocked();
    pthread_mutex_unlock(&gStateLock);

    // Official Typeless Mi.waitForDeviceInfoReadiness: query getDeviceInfo once on RFCOMM open
    // (deferred if CoreAudio HFP went offline or an external HFP/SCO call / dictation is active).
    pthread_mutex_lock(&gStateLock);
    bool coreAudioOnline = (gCachedSoundcoreDev != kAudioObjectUnknown);
    pthread_mutex_unlock(&gStateLock);
    if (!coreAudioOnline) {
        self.pendingInitialDeviceInfo = YES;
        logMsg("RFCOMM connected to soundcore Work (CH %u) while CoreAudio HFP offline — deferring getDeviceInfo",
               (unsigned)ch.getChannelID);
    } else if ([self isBridgeBusy]) {
        self.pendingInitialDeviceInfo = YES;
        logMsg("RFCOMM connected to soundcore Work (CH %u) — deferring getDeviceInfo until audio/SCO is idle",
               (unsigned)ch.getChannelID);
    } else {
        logMsg("RFCOMM connected to soundcore Work (CH %u) — querying getDeviceInfo (official Typeless protocol)",
               (unsigned)ch.getChannelID);
        [self startDeviceInfoProbe];
    }
}

- (void)rfcommChannelClosed:(IOBluetoothRFCOMMChannel *)ch {
    if (ch != self.channel) return; // Ignore stale channel callbacks
    logMsg("RFCOMM channel closed");
    [self resetChannelStateAndClose];
    gPendingStopEcho = false;
    gPendingStopEchoArmedAtMs = 0; gSharedStartSent=0;
    pthread_mutex_lock(&gStateLock);
    gRfcommConnected = false;
    gPendantHbWindowActive = false;
    gPendantFirstHbAcked = false;
    clearPendantMetadataLocked();
    gPcStartPendingUntil = 0;
    gPcStopGraceUntil = 0;
    gMacStartPendingUntil = 0;
    gMacCancelOnOpen = false;
    gMacStopGraceUntil = 0;
    gPendingPendantStopSync = false;
    gNeedMacStopSync = false;
    cancelDeferredMacStartLocked("rfcomm_closed");
    gPendantCaptureOwned = false;
    cancelPrewarmTimerLocked();
    reconcileCaptureLocked("rfcomm_closed");
    writeStatusFileLocked();
    pthread_mutex_unlock(&gStateLock);
}

static bool frameMatches(const uint8_t *f, uint8_t group, uint8_t cmd) {
    return (f[2] == 0x01 && f[3] == group && f[4] == cmd) ||
           (f[2] == group && f[3] == 0x01 && f[4] == cmd);
}

- (void)recordButtonReply {
    self.lastRxMs = nowMs();
    atomic_store(&gPendantLastReplyUnix, (int64_t)time(NULL));
    self.missedHeartbeats = 0;
    if (self.deviceInfoReady) {
        // A late valid reply clears suspicion about transport liveness. An
        // initial handshake still needs a well-formed D3200 info response.
        self.deviceInfoPending = NO;
        self.deviceInfoRetries = 0;
        if ([self.pendingReopenReason isEqualToString:@"info_timeout"])
            self.pendingReopenReason = nil;
    }
}

- (void)handleSoundcoreFrame:(const uint8_t *)f length:(size_t)len {
    if (f[0] == 0x55 && f[1] == 0xbb) return; // Ignore echoed host frames
    const uint8_t *payload = f + 7;
    size_t plen = len - 8;

    // 1. Device info (group=1, cmd=1) — matches official Typeless Py.decodeDeviceInfo
    if (frameMatches(f, 0x01, 0x01)) {
        if (plen >= 22 && payload[0] == '3' && payload[1] == '2' && payload[2] == '0' && payload[3] == '0') {
            self.deviceInfoPending = NO;
            self.deviceInfoRetries = 0;
            char fw[6] = {0};
            for (int i = 0; i < 5; i++) {
                uint8_t b = payload[10 + i];
                if (b == 0x00) break;
                fw[i] = (b >= 0x20 && b <= 0x7e) ? (char)b : '.';
            }
            uint8_t rawBat = payload[15];
            uint8_t rawCaseBat = payload[16];
            int batPct = normalizeD3200Battery(rawBat);
            int caseBatPct = normalizeD3200Battery(rawCaseBat);
            int mode = (int)payload[17];
            int micOn = (int)payload[18];
            int hfp = (int)payload[19];
            int spp = (int)payload[20];
            int sco = (int)payload[21];
            const char *color = (plen >= 23 && payload[22] == 0x01) ? "white" : "black";
            NSString *colorStr = [NSString stringWithUTF8String:color];

            BOOL changed = (!self.deviceInfoLoggedOnce ||
                            mode != self.lastMode || micOn != self.lastMicOn ||
                            hfp != self.lastHfp || spp != self.lastSpp ||
                            sco != self.lastSco || batPct != self.lastBat ||
                            caseBatPct != self.lastCaseBat ||
                            ![colorStr isEqualToString:(self.lastColor ?: @"")]);
            self.deviceInfoLoggedOnce = YES;
            self.lastMode = mode; self.lastMicOn = micOn;
            self.lastHfp = hfp; self.lastSpp = spp;
            self.lastSco = sco; self.lastBat = batPct;
            self.lastCaseBat = caseBatPct; self.lastColor = colorStr;

            if (changed) {
                char batBuf[24], caseBatBuf[24];
                if (batPct >= 0) snprintf(batBuf, sizeof(batBuf), "%d%%", batPct);
                else snprintf(batBuf, sizeof(batBuf), "unknown(0x%02x)", (unsigned)rawBat);
                if (caseBatPct >= 0) snprintf(caseBatBuf, sizeof(caseBatBuf), "%d%%", caseBatPct);
                else snprintf(caseBatBuf, sizeof(caseBatBuf), "unknown(0x%02x)", (unsigned)rawCaseBat);
                logMsg("soundcore Work info: fw=%s bat=%s caseBat=%s mode=%d(%s) micOn=%d hfp=%d spp=%d sco=%d color=%s (plen=%zu)",
                       fw, batBuf, caseBatBuf, mode,
                       mode == 1 ? "vibework" : (mode == 0 ? "normal" : "unknown"),
                       micOn, hfp, spp, sco, color, plen);
                char infoHex[3 * 64 + 1] = {0};
                size_t ip = 0;
                for (size_t i = 0; i < plen && i < 64 && ip + 4 < sizeof(infoHex); i++) {
                    ip += (size_t)snprintf(infoHex + ip, sizeof(infoHex) - ip, "%s%02x", i ? " " : "", payload[i]);
                }
                logMsg("soundcore Work info raw payload (%zu B): %s", plen, infoHex);
            }
            if (spp == 1) {
                self.deviceInfoReady = YES;
                self.pendingInitialDeviceInfo = NO;
                self.consecutiveFailures = 0;
                if ([self.pendingReopenReason isEqualToString:@"spp_not_ready"])
                    self.pendingReopenReason = nil;
                [self recordButtonReply];
                if (self.trayRefreshGen) {
                    if (elapsedMs(nowMs(), self.trayRefreshAtMs) < 15000ULL)
                        reportButtonRefresh(self.trayRefreshGen, mode == 1 ? 2 : 3);
                    self.trayRefreshGen = 0;
                }
            }
            pthread_mutex_lock(&gStateLock);
            snprintf(gPendantFirmware, sizeof(gPendantFirmware), "%s", fw);
            gPendantMode = mode;
            gPendantMicOn = micOn;
            gPendantBattery = batPct;
            gPendantCaseBattery = caseBatPct;
            snprintf(gPendantColor, sizeof(gPendantColor), "%s", color);
            writeStatusFileLocked();
            pthread_mutex_unlock(&gStateLock);

            if (mode != 1) {
                logMsg("WARNING: soundcore Work mode=%d (expected 1=vibework)", mode);
            }
            if (spp != 1) {
                self.deviceInfoReady = NO;
                logMsg("WARNING: soundcore Work spp=%d; recovering RFCOMM", spp);
                [self handleRfcommFailure:@"spp_not_ready"];
                return;
            }
        }
        return;
    }

    // 2. Heartbeat ack (group=1, cmd=3) — official TOTA payload is 1 byte: 0x00 (OK)
    if (frameMatches(f, 0x01, 0x03)) {
        if (plen == 1 && payload[0] == 0x00) {
            [self recordButtonReply];
            self.lastHeartbeatAckMs = self.lastRxMs;
            uint64_t totalAcks = atomic_fetch_add_explicit(&gPendantHbAcks, 1, memory_order_relaxed) + 1;
            if (!self.firstHeartbeatAcked) {
                self.firstHeartbeatAcked = YES;
                if (self.deviceInfoReady) self.consecutiveFailures = 0;
                logMsg("soundcore Work heartbeat ACKed (mode=%d spp=%d total_acks=%llu cadence=%s)",
                       self.lastMode, self.lastSpp, (unsigned long long)totalAcks,
                       self.hbWindowActive ? "3s" : "3s idle");
                pthread_mutex_lock(&gStateLock);
                gPendantFirstHbAcked = true;
                writeStatusFileLocked();
                pthread_mutex_unlock(&gStateLock);
            }
        } else {
            logMsg("WARNING: soundcore Work unexpected heartbeat ACK (plen=%zu first=0x%02x)",
                   plen, plen > 0 ? (unsigned)payload[0] : 0U);
        }
        return;
    }

    // 3. flushDone (group=2, cmd=2) or (b2=2, b3=2, b4=1) -> reply with Dy ack
    if (frameMatches(f, 0x02, 0x02) || (f[2] == 0x02 && f[3] == 0x02 && f[4] == 0x01)) {
        if (plen == 0) {
            [self recordButtonReply];
            logMsg("Pendant RFCOMM flushDone received (b2=0x%02x b3=0x%02x b4=0x%02x) -> replying flushAck",
                   (unsigned)f[2], (unsigned)f[3], (unsigned)f[4]);
            static const uint8_t flushAck[] = {0x55, 0xbb, 0x00, 0x02, 0x02, 0x08, 0x00, 0x1c};
            [self enqueueFrame:flushAck length:sizeof(flushAck) tag:@"flushAck"];
        } else {
            logMsg("WARNING: Pendant RFCOMM invalid flushDone (b2=0x%02x b3=0x%02x b4=0x%02x plen=%zu)",
                   (unsigned)f[2], (unsigned)f[3], (unsigned)f[4], plen);
        }
        return;
    }

    // 4. Physical double-tap dictation state event (group=2, cmd=1)
    if (frameMatches(f, 0x02, 0x01) && plen == 1) {
        uint8_t val = payload[0];
        if (val <= 0x02) [self recordButtonReply];
        uint64_t now = nowMs();
        logMsg("Pendant RFCOMM dictation event (raw=0x%02x)", (unsigned)val);
        if (consumeStartReply(val,now)) {
            logMsg("Pendant confirmed shared microphone start");
            return;
        }
        if (consumeStopReply(val, now)) {
            uint64_t dt = elapsedMs(now, gPendingStopEchoArmedAtMs);
            atomic_fetch_add(&gIgnoredStopReplies, 1);
            logMsg("Absorbed one-shot pendant stopDictation echo ack (raw=0x00, dt=%llums)",
                   (unsigned long long)dt);
            return;
        }
        if (val == 0x00 || val == 0x01 || val == 0x02) {
            pthread_mutex_lock(&gStateLock);
            _unprovenT3=false;
            gTapsThisLink++;
            gLastTapUnix = (int64_t)time(NULL);
            pthread_mutex_unlock(&gStateLock);
            _shared=(SharedMic){0};
            [self handlePendantDictationToggle:val];
        }
        return;
    }

    // 5. Log any unrecognized RFCOMM frame in hex for visibility
    char hex[192] = {0};
    size_t pos = 0;
    size_t lim = len < 48 ? len : 48;
    for (size_t i = 0; i < lim && pos + 3 < sizeof(hex); i++) {
        pos += (size_t)snprintf(hex + pos, sizeof(hex) - pos, "%s%02x", i ? " " : "", f[i]);
    }
    logMsg("RFCOMM unhandled frame (%zu B): %s", len, hex);
}

static bool allowIdleStart(bool pc, bool pcReady, bool pcOtherAudio, bool macOtherAudio,
                           bool online, bool axTrusted) {
    return online && !pcOtherAudio && !macOtherAudio && (pc ? pcReady : axTrusted);
}

- (void)handlePendantDictationToggle:(uint8_t)rawVal {
    // Observe live per-process CoreAudio state OUTSIDE gStateLock.
    // Ignore rawVal when deciding START vs STOP (rawVal is only the pendant's flip-flop bit,
    // which inverts whenever host/ChatGPT opens SCO).
    AudioProcessSnapshot snap = queryAudioProcessSnapshot();
    uint64_t now = nowMs();
    if (snap.otherExternalRunning || self.lastExternalAudioActive) _tapDuringSharedUse=true;
    bool cursorOnPc = isCursorOnPC();
    bool axTrusted = atomic_load_explicit(&gCachedAxTrusted, memory_order_acquire);

    bool shouldPostImmediateF18 = false;
    uint64_t deferredMacStartDelayMs = 0;
    uint64_t deferredMacStartGen = 0;
    bool needImmediatePendantStop = false;
    bool startedDictation = false;
    bool resetLastTypelessRunning = false;

    pthread_mutex_lock(&gStateLock);
    gObservedTypelessRunning = snap.typelessRunning;
    if (snap.typelessRunning && gMacStartPendingUntil != 0ULL) {
        gMacStartPendingUntil = 0ULL;
        gMacCancelOnOpen = false;
    }

    bool pcBusy  = isPcBusyLocked(now);
    bool macBusy = isMacBusyLocked(now, snap.typelessRunning);

    if (pcBusy) {
        // Observed live state: PC dictation is active or start-pending -> route STOP to PC
        gPcStartPendingUntil = 0ULL;
        gPcStopGraceUntil = now + 2000ULL;
        gPendantCaptureOwned = false;
        cancelPrewarmTimerLocked();
        gDoubleTapCount++;
        snprintf(gLastDoubleTapRoute, sizeof(gLastDoubleTapRoute), "pc");
        logMsg("Pendant tap STOP (raw=0x%02x) -> routing to WINDOWS PC (clientCapture=%d clientRequested=%d)",
               (unsigned)rawVal, gClientCaptureActive ? 1 : 0, gClientRequestedCapture ? 1 : 0);
        if (rawVal == 0x01) {
            gPendingPendantStopSync = true;
        }
        reconcileCaptureLocked("pendant_pc_stop");
        if (!gStreaming && gPendingPendantStopSync) {
            gPendingPendantStopSync = false;
            needImmediatePendantStop = true;
        }
        if (gClientFd >= 0) {
            enqueueSendPacketLocked(PKT_DICTATE_ACTION, 0, NULL, 0);
        }
    } else if (macBusy) {
        // Observed live state: Mac Typeless is active or start-pending -> route STOP to Mac (NO dead-zone delay!)
        bool wasDeferredStart = cancelDeferredMacStartLocked("pendant_mac_stop");
        gMacStartPendingUntil = 0ULL;
        gMacCancelOnOpen = false;
        gMacStopGraceUntil = now + 700ULL;
        gDoubleTapCount++;
        snprintf(gLastDoubleTapRoute, sizeof(gLastDoubleTapRoute), "mac");
        if (rawVal == 0x01) {
            gNeedMacStopSync = true;
            gMacStopSyncArmedAtMs = now;
        }
        if (!wasDeferredStart && !snap.typelessRunning) {
            // F18 toggles. Sending a blind second press after a denied start can reopen Typeless.
            gMacStartPendingUntil = now + 1800ULL;
            gMacCancelOnOpen = true;
            logMsg("Pendant STOP during Mac startup: wait for confirmed recording before toggling");
        } else if (wasDeferredStart) {
            logMsg("Pendant tap STOP (raw=0x%02x) -> cancelled deferred Mac Hex START before dispatch",
                   (unsigned)rawVal);
        } else {
            logMsg("Pendant tap STOP (raw=0x%02x) -> routing to MAC (Hex stop, recording=%d)",
                   (unsigned)rawVal, snap.typelessRunning ? 1 : 0);
            shouldPostImmediateF18 = true;
        }
    } else if (!allowIdleStart(cursorOnPc, gClientFd >= 0 && gClientVbcableReady,
                                gClientOtherCapture || gClientRequestedCapture, blocksPendantStart(snap,cursorOnPc),
                                gCachedSoundcoreDev != kAudioObjectUnknown && gRfcommConnected &&
                                !gPendantSystemSleeping && !gShuttingDown, axTrusted)) {
        gBlockedStarts++;
        logMsg("Blocked idle pendant START (cursor=%s, pcReady=%d, pcAudio=%d, macAudio=%d, ax=%d)",
               cursorOnPc ? "PC" : "Mac", gClientFd >= 0 && gClientVbcableReady,
               gClientOtherCapture || gClientRequestedCapture, snap.otherExternalRunning, axTrusted);
        // A real tap during an unrelated recording must not disrupt that app.
        if (rawVal == 1 && !snap.otherExternalRunning && !gClientOtherCapture && !gStreaming)
            needImmediatePendantStop = true;
    } else if (cursorOnPc) {
        // Idle + Synergy on PC + PC bridge connected with VB-Cable ready -> route START to PC
        refreshCachedSoundcoreDeviceLocked(true);
        bool devAvailable = (gCachedSoundcoreDev != kAudioObjectUnknown);
        if (!devAvailable) {
            logMsg("Pendant tap START blocked while cursor on PC (raw=0x%02x dev=0); NOT leaking to Mac",
                   (unsigned)rawVal);
            if (rawVal == 0x01) needImmediatePendantStop = true;
        } else {
            gPendingPendantStopSync = false;
            gNeedMacStopSync = false;
            gPcStopGraceUntil = 0ULL;
            gPcStartPendingUntil = now + 8000ULL;
            gPendantCaptureOwned = true;
            if (!reconcileCaptureLocked("pendant_pc_start")) {
                logMsg("Pendant tap START on PC failed to arm capture (raw=0x%02x); rolling back without leaking to Mac",
                       (unsigned)rawVal);
                gPcStartPendingUntil = 0ULL;
                gPendantCaptureOwned = false;
                if (rawVal == 0x01 && !gStreaming) needImmediatePendantStop = true;
            } else {
                gDoubleTapCount++;
                snprintf(gLastDoubleTapRoute, sizeof(gLastDoubleTapRoute), "pc");
                if (snap.otherExternalRunning) {
                    logMsg("WARNING: External audio/SCO active (%s) when starting PC dictation",
                           snap.otherProcessDesc[0] ? snap.otherProcessDesc : "external");
                }
                logMsg("Pendant tap START (raw=0x%02x) -> routing to WINDOWS PC (Synergy on PC, VB-Cable ready)",
                       (unsigned)rawVal);
                if (!gClientCaptureActive) {
                    startPrewarmTimerLocked();
                }
                enqueueSendPacketLocked(PKT_DICTATE_ACTION, 1, NULL, 0);
                startedDictation = true;
                resetLastTypelessRunning = true;
            }
        }
    } else {
        // Local cursor only. Never fall through to Mac while Synergy points at the PC.
        if (!axTrusted) {
            logMsg("Pendant tap START to Mac blocked (raw=0x%02x): Accessibility not trusted",
                   (unsigned)rawVal);
            if (rawVal == 0x01) needImmediatePendantStop = true;
        } else {
            gPendingPendantStopSync = false;
            gNeedMacStopSync = false;
            gMacStopGraceUntil = 0ULL;
            if (snap.otherExternalRunning) {
                logMsg("Mac Hex starting with shared T3 input (%s)",
                       snap.otherProcessDesc[0] ? snap.otherProcessDesc : "external");
            }
            uint64_t elMs = 0;
            uint64_t delayMs = computeScoDeadzoneDelayMs(now, &elMs, true);
            gMacCancelOnOpen = false;
            gMacStartPendingUntil = now + delayMs + 3500ULL;
            gDoubleTapCount++;
            snprintf(gLastDoubleTapRoute, sizeof(gLastDoubleTapRoute), "mac");
            if (delayMs > 0ULL) {
                gMacStartDeferred = true;
                deferredMacStartGen = ++gMacStartDeferredGen;
                deferredMacStartDelayMs = delayMs;
                gScoDeadzoneGuards++;
                logMsg("Pendant tap START (raw=0x%02x) -> deferring Mac Hex by %llums (SCO teardown dead-zone guard, elapsed=%.3fs)",
                       (unsigned)rawVal, (unsigned long long)delayMs, (double)elMs / 1000.0);
            } else {
                gMacStartDeferred = false;
                gMacStartDeferredGen++;
                logMsg("Pendant tap START (raw=0x%02x) -> routing to MAC", (unsigned)rawVal);
                shouldPostImmediateF18 = true;
            }
            startedDictation = true;
            resetLastTypelessRunning = true;
        }
    }
    writeStatusFileLocked();
    pthread_mutex_unlock(&gStateLock);

    // A physical tap flips the hardware mic independently of Hex. Preserve
    // T3's live session on either edge of an accepted local Hex toggle.
    if ((shouldPostImmediateF18 || deferredMacStartDelayMs) && rawVal==0 &&
        snap.otherExternalRunning && snap.t3Input && !snap.unrelatedInput) {
        static const uint8_t startCmd[]={0x55,0xbb,0x00,0x02,0x01,0x09,0x00,0x01,0x1d};
        [self enqueueFrame:startCmd length:sizeof(startCmd) tag:@"sharedStart"];
    }
    _localStopSent=(shouldPostImmediateF18 && !startedDictation) ? now : 0;
    _manual=(ManualFinish){.fromButton=startedDictation && (shouldPostImmediateF18 || deferredMacStartDelayMs)};
    if (resetLastTypelessRunning) {
        self.lastTypelessRunning = NO;
    }
    if (shouldPostImmediateF18) {
        controlHex(startedDictation);
    } else if (deferredMacStartDelayMs > 0ULL) {
        uint64_t gen = deferredMacStartGen;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(deferredMacStartDelayMs * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            bool fire = false;
            AudioProcessSnapshot live = queryAudioProcessSnapshot();
            pthread_mutex_lock(&gStateLock);
            if (gMacStartDeferred && gMacStartDeferredGen == gen) {
                gMacStartDeferred = false;
                uint64_t at = nowMs();
                fire = !isCursorOnPC() && !live.typelessRunning && at < gMacStartPendingUntil &&
                       !isPcBusyLocked(at) && allowIdleStart(false, false,
                         gClientOtherCapture || gClientRequestedCapture, blocksPendantStart(live,false),
                         gCachedSoundcoreDev != kAudioObjectUnknown && gRfcommConnected &&
                         !gPendantSystemSleeping && !gShuttingDown, atomic_load(&gCachedAxTrusted));
                if (!fire) {
                    gBlockedStarts++;
                    gMacStartPendingUntil = 0;
                    gMacCancelOnOpen = false;
                    logMsg("Cancelled stale deferred Mac START (target or availability changed)");
                }
                writeStatusFileLocked();
            }
            pthread_mutex_unlock(&gStateLock);
            if (fire) {
                logMsg("Executing deferred Mac Hex START after SCO dead-zone guard");
                controlHex(YES);
            }
        });
    }
    if (needImmediatePendantStop) {
        [self sendStopDictation];
    }
    // Mirror official Typeless lc() immediately when pendant starts a dictation
    if (startedDictation) {
        [self onDictationStarted];
    }
}

- (void)rfcommChannelData:(IOBluetoothRFCOMMChannel *)ch data:(void *)dataPointer length:(size_t)dataLength {
    if (ch != self.channel) return;
    if (!dataPointer || dataLength == 0) return;

    // Raw RX visibility: log every inbound chunk except the plain heartbeat ACK, rate-limited to
    // 30 lines/min, so a pendant that stops (or changes how it) reports taps is visible in this log.
    {
        static const uint8_t kHbAck[] = {0xbb, 0x55, 0x01, 0x01, 0x03, 0x09, 0x00, 0x00, 0x1e};
        static uint64_t rawWindowStartMs = 0;
        static uint32_t rawLinesInWindow = 0;
        const uint8_t *rb = (const uint8_t *)dataPointer;
        bool isHbAck = (dataLength == sizeof(kHbAck) && memcmp(rb, kHbAck, sizeof(kHbAck)) == 0);
        if (!isHbAck) {
            uint64_t rnow = nowMs();
            if (rawWindowStartMs == 0ULL || elapsedMs(rnow, rawWindowStartMs) >= 60000ULL) {
                rawWindowStartMs = rnow;
                rawLinesInWindow = 0;
            }
            if (rawLinesInWindow < 30) {
                rawLinesInWindow++;
                char rawHex[3 * 48 + 1] = {0};
                size_t rp = 0;
                for (size_t i = 0; i < dataLength && i < 48 && rp + 4 < sizeof(rawHex); i++) {
                    rp += (size_t)snprintf(rawHex + rp, sizeof(rawHex) - rp, "%s%02x", i ? " " : "", rb[i]);
                }
                logMsg("RFCOMM RX raw (%zu B): %s%s", dataLength, rawHex, dataLength > 48 ? " ..." : "");
            }
        }
    }

    // A truncated frame left behind at idle could hide the first real tap
    // beneath its stale length field. Keep normal adjacent fragments intact.
    uint64_t received = nowMs();
    if (self.rxBuf.length && self.partialFrameMs && elapsedMs(received, self.partialFrameMs) >= 2000ULL)
        self.rxBuf.length = 0;
    [self.rxBuf appendBytes:dataPointer length:dataLength];

    // A callback (e.g. spp_not_ready) can reset the channel and clear rxBuf.
    // Parse a stable snapshot and never trim the buffer of a replacement channel.
    NSData *snapshot = [self.rxBuf copy];
    const uint8_t *buf = (const uint8_t *)snapshot.bytes;
    size_t total = snapshot.length;
    size_t pos = 0;

    while (pos < total) {
        // Find 0xBB 0x55 or 0x55 0xBB frame prefix
        size_t found = total;
        for (size_t i = pos; i + 1 < total; i++) {
            if ((buf[i] == 0xbb && buf[i+1] == 0x55) || (buf[i] == 0x55 && buf[i+1] == 0xbb)) {
                found = i;
                break;
            }
        }
        if (found == total) {
            // Keep trailing 0xbb/0x55 byte if it might start the next frame
            uint8_t last = buf[total - 1];
            pos = (last == 0xbb || last == 0x55) ? (total - 1) : total;
            break;
        }
        pos = found;
        if (total - pos < 7) break; // Wait for header + length
        uint16_t flen = (uint16_t)buf[pos + 5] | ((uint16_t)buf[pos + 6] << 8);
        if (flen < 8 || flen > 256) {
            pos += 1;
            continue;
        }
        if (total - pos < flen) break; // Wait for complete frame

        uint8_t sum = 0;
        for (size_t i = 0; i < (size_t)flen - 1; i++) sum = (uint8_t)(sum + buf[pos + i]);
        if (sum != buf[pos + flen - 1]) {
            pos += 1;
            continue;
        }
        [self handleSoundcoreFrame:(buf + pos) length:flen];
        if (ch != self.channel || self.rxBuf.length < total) return;
        pos += flen;
    }

    if (pos > 0) {
        [self.rxBuf replaceBytesInRange:NSMakeRange(0, pos) withBytes:NULL length:0];
    }
    if (self.rxBuf.length > 4096) {
        self.rxBuf.length = 0;
    }
    self.partialFrameMs = self.rxBuf.length ? received : 0;
}

@end

static void sendPendantStopDictationAsync(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [gPendantCtrl sendStopDictation];
    });
}

static void notifyPendantDictationStartedAsync(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [gPendantCtrl onDictationStarted];
    });
}

static void notifyPendantDictationStoppedAsync(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [gPendantCtrl onDictationStopped];
    });
}

static void notifyPendantCoreAudioReappearedAsync(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [gPendantCtrl onCoreAudioSoundcoreReappeared];
    });
}

static void notifyPendantCoreAudioDisappearedAsync(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [gPendantCtrl onCoreAudioSoundcoreDisappeared];
    });
}

// ============================================================================
// Audio Sender & TCP Server Threads
// ============================================================================

static void *audioSenderThread(void *arg) {
    (void)arg;
    uint8_t drainBuf[64];
    uint8_t payload[4 + kFrameBytes];

    while (atomic_load(&gRunning)) {
        struct pollfd pfd = { .fd = gWakePipe[0], .events = POLLIN, .revents = 0 };
        int r = poll(&pfd, 1, 200);
        if (r > 0 && (pfd.revents & POLLIN)) {
            while (read(gWakePipe[0], drainBuf, sizeof(drainBuf)) > 0) {}
        }

        for (;;) {
            // Start/stop can flush the ring and replace the client. Snapshot, consume and
            // associate the slot with the same client under one lock. Network I/O stays outside.
            pthread_mutex_lock(&gStateLock);
            uint32_t rd = atomic_load_explicit(&gRingRead, memory_order_relaxed);
            uint32_t wr = atomic_load_explicit(&gRingWrite, memory_order_acquire);
            if (rd == wr) {
                pthread_mutex_unlock(&gStateLock);
                break;
            }

            if ((wr - rd) > 10) {
                uint32_t skip = (wr - rd) - 4;
                rd += skip;
                atomic_fetch_add(&gPacketsDropped, skip);
            }

            AudioSlot *slot = &gRing[rd & (kRingSlots - 1)];
            uint32_t seq = slot->seq;
            memcpy(payload, &seq, 4);
            memcpy(payload + 4, slot->samples, kFrameBytes);
            atomic_store_explicit(&gRingRead, rd + 1, memory_order_release);

            uint64_t targetGen = (gClientFd >= 0 && gStreaming) ? gClientGen : 0;
            pthread_mutex_unlock(&gStateLock);

            if (targetGen != 0) {
                __block bool sentOk = false;
                const uint8_t *payloadPtr = payload;
                dispatch_sync(gNetSendQueue, ^{
                    if (gActiveSendFd >= 0 && gActiveSendGen == targetGen) {
                        if (sendPacketRawFd(gActiveSendFd, PKT_AUDIO, 0, payloadPtr, sizeof(payload))) {
                            sentOk = true;
                        } else {
                            logMsg("Audio send failed (errno=%d); closing client socket", errno);
                            shutdown(gActiveSendFd, SHUT_RDWR);
                            gActiveSendFd = -1;
                        }
                    }
                });
                if (sentOk) {
                    atomic_fetch_add(&gPacketsSent, 1);
                }
            }
        }
    }
    return NULL;
}

static bool gWasSoundcoreOnline = false;

static void handleDevicesChanged(void) {
    bool reappeared = false;
    bool disappeared = false;
    pthread_mutex_lock(&gStateLock);
    AudioDeviceID oldDev = gCachedSoundcoreDev;
    refreshCachedSoundcoreDeviceLocked(true);
    AudioDeviceID dev = gCachedSoundcoreDev;
    bool onlineNow = (dev != kAudioObjectUnknown);
    if (onlineNow && !gWasSoundcoreOnline) reappeared = true;
    if (!onlineNow && (gWasSoundcoreOnline || oldDev != kAudioObjectUnknown)) disappeared = true;
    gWasSoundcoreOnline = onlineNow;
    if (gStreaming && (dev == kAudioObjectUnknown || dev != gActiveDeviceId)) {
        logMsg("soundcore Work disconnected or device ID changed (%u -> %u)", (unsigned)gActiveDeviceId, (unsigned)dev);
        stopCaptureLocked("device_changed");
        if (dev != kAudioObjectUnknown && shouldCaptureLocked()) {
            reconcileCaptureLocked("device_changed_restart");
        } else {
            notifyClientStatusLocked(dev == kAudioObjectUnknown ? "device_offline" : NULL);
        }
    } else if (!gStreaming && !gCaptureStartDeferred && dev != kAudioObjectUnknown && shouldCaptureLocked()) {
        logMsg("soundcore Work reappeared while capture desired; reconciling capture");
        reconcileCaptureLocked("device_reappeared");
    } else {
        notifyClientStatusLocked(NULL);
    }
    pthread_mutex_unlock(&gStateLock);
    enforceDefaultInputPolicy("devices_changed");
    if (reappeared) {
        notifyPendantCoreAudioReappearedAsync();
    } else if (disappeared) {
        notifyPendantCoreAudioDisappearedAsync();
    }
}

// Caller holds gStateLock. Audio is generic (T3, calls, tests, Typeless).
// Only PKT_CLIENT_STATE owns the Typeless state. A generic stop must never
// send a stopDictation command or clear an outstanding button press.
static bool applyClientControlLocked(uint8_t type, uint8_t flags, uint64_t now) {
    if (type == PKT_START || type == PKT_STOP) {
        gClientRequestedCapture = type == PKT_START;
        reconcileCaptureLocked(gClientRequestedCapture ? "client_start" : "client_stop");
        if (type == PKT_STOP) notifyClientStatusLocked(NULL);
    } else if (type == PKT_CLIENT_STATE) {
        const bool wasActive = gClientCaptureActive;
        gClientVbcableReady = (flags & 1) != 0;
        gClientCaptureActive = (flags & 2) != 0;
        gClientOtherCapture = (flags & 4) != 0;
        const bool rejected = (flags & 8) && gPendantCaptureOwned && !gClientCaptureActive;
        if (gClientCaptureActive) {
            gPcStartPendingUntil = 0;
            cancelPrewarmTimerLocked();
            if (!wasActive && now >= gPcStopGraceUntil) gPendingPendantStopSync = false;
        } else if (wasActive || rejected) {
            gPcStartPendingUntil = 0;
            gPendantCaptureOwned = false;
            cancelPrewarmTimerLocked();
            if (now >= gPcStopGraceUntil) gPendingPendantStopSync = true;
            if (rejected) logMsg("PC rejected pendant START; releasing pre-warm");
            reconcileCaptureLocked(rejected ? "client_start_rejected" : "client_capture_ended");
        }
    }
    writeStatusFileLocked();
    if (!gStreaming && gPendingPendantStopSync && !gClientCaptureActive &&
        !gPendantCaptureOwned && !gCaptureStartDeferred) {
        gPendingPendantStopSync = false;
        return true;
    }
    return false;
}

static void handleClientLoop(int fd, const char *peerStr) {
    FrameHeader hdr;
    if (!recvAllTimeout(fd, &hdr, sizeof(hdr), 3000) ||
        hdr.magic[0] != 'S' || hdr.magic[1] != 'M' ||
        hdr.type != PKT_HELLO || hdr.payload_len == 0 || hdr.payload_len > 256) {
        logMsg("Rejected client %s: invalid or timed-out HELLO", peerStr);
        close(fd);
        return;
    }
    char recvTok[257];
    if (!recvAllTimeout(fd, recvTok, hdr.payload_len, 2000)) {
        close(fd);
        return;
    }
    recvTok[hdr.payload_len] = '\0';
    size_t expectedLen = strlen(gTokenHex);
    if (hdr.payload_len != expectedLen || !constantTimeEq(recvTok, gTokenHex, expectedLen)) {
        logMsg("Rejected client %s: authentication token mismatch", peerStr);
        close(fd);
        return;
    }

    bool supersedePendantStop = false;
    uint64_t myGen = 0;
    bool incomingIsLoopback = (strncmp(peerStr, "127.0.0.1:", 10) == 0);
    pthread_mutex_lock(&gStateLock);
    if (gClientFd >= 0 && !incomingIsLoopback && strncmp(gClientPeer, "127.0.0.1:", 10) == 0) {
        logMsg("Deferring remote client %s while local loopback client %s is active", peerStr, gClientPeer);
        pthread_mutex_unlock(&gStateLock);
        close(fd);
        return;
    }
    if (gClientFd >= 0) {
        logMsg("Superseding previous client %s with %s", gClientPeer, peerStr);
        uint64_t now = nowMs();
        bool wasPcBusy = isPcBusyLocked(now) || gPendantCaptureOwned;
        gClientFd = -1;
        gClientVbcableReady = false;
        gClientCaptureActive = false;
        gClientOtherCapture = false;
        gClientRequestedCapture = false;
        gPendantCaptureOwned = false;
        gPcStartPendingUntil = 0ULL;
        gPcStopGraceUntil = 0ULL;
        cancelPrewarmTimerLocked();
        if (wasPcBusy) {
            gPendingPendantStopSync = true;
        }
        reconcileCaptureLocked("new_client_reset");
        if (!gStreaming && gPendingPendantStopSync) {
            gPendingPendantStopSync = false;
            supersedePendantStop = true;
        }
    }
    gClientFd = fd;
    myGen = ++gClientGen;
    snprintf(gClientPeer, sizeof(gClientPeer), "%s", peerStr);
    gClientVbcableReady = false;
    gClientCaptureActive = false;
    gClientOtherCapture = false;
    gClientRequestedCapture = false;

    dispatch_async(gNetSendQueue, ^{
        if (gActiveSendFd >= 0) {
            shutdown(gActiveSendFd, SHUT_RDWR);
        }
        gActiveSendFd = fd;
        gActiveSendGen = myGen;
    });

    uint8_t st = computeStatusLocked();
    const char *welcomeInfo = "soundcore Work|16000|1|16";
    enqueueSendPacketLocked(PKT_WELCOME, st, welcomeInfo, (uint32_t)strlen(welcomeInfo));
    writeStatusFileLocked();
    logMsg("Authenticated client %s (status=%s)", peerStr, statusName(st));
    pthread_mutex_unlock(&gStateLock);

    if (supersedePendantStop) {
        sendPendantStopDictationAsync();
    }

    uint8_t body[1024];
    while (atomic_load(&gRunning)) {
        if (!recvAllTimeout(fd, &hdr, sizeof(hdr), 25000)) {
            logMsg("Client %s disconnected or timed out", peerStr);
            break;
        }
        if (hdr.magic[0] != 'S' || hdr.magic[1] != 'M' || hdr.payload_len > sizeof(body)) {
            logMsg("Client %s protocol framing error (len=%u)", peerStr, hdr.payload_len);
            break;
        }
        if (hdr.payload_len > 0 && !recvAllTimeout(fd, body, hdr.payload_len, 3000)) {
            break;
        }

        if (hdr.type == PKT_PING) {
            pthread_mutex_lock(&gStateLock);
            if (gClientFd == fd && gClientGen == myGen) {
                uint8_t curSt = computeStatusLocked();
                enqueueSendPacketLocked(PKT_PONG, curSt, body, hdr.payload_len);
            }
            pthread_mutex_unlock(&gStateLock);
        } else if (hdr.type == PKT_BUTTON_REFRESH) {
            if (hdr.payload_len != 0 || hdr.flags != 0) break;
            const uint64_t requestedAt = nowMs();
            dispatch_async(dispatch_get_main_queue(), ^{
                [gPendantCtrl refreshButtonForClient:myGen requestedAt:requestedAt];
            });
        } else if (hdr.type == PKT_START || hdr.type == PKT_STOP || hdr.type == PKT_CLIENT_STATE) {
            if (hdr.payload_len != 0 || (hdr.type != PKT_CLIENT_STATE && hdr.flags != 0) ||
                (hdr.flags & ~0x0f) != 0) {
                logMsg("Invalid client control frame; closing connection");
                break;
            }
            bool needPendantStop = false;
            pthread_mutex_lock(&gStateLock);
            if (gClientFd == fd && gClientGen == myGen)
                needPendantStop = applyClientControlLocked(hdr.type, hdr.flags, nowMs());
            pthread_mutex_unlock(&gStateLock);
            if (needPendantStop) sendPendantStopDictationAsync();
        }
    }

    bool needPendantStop = false;
    pthread_mutex_lock(&gStateLock);
    if (gClientFd == fd && gClientGen == myGen) {
        uint64_t now = nowMs();
        bool wasPcBusy = isPcBusyLocked(now) || gPendantCaptureOwned;
        gClientFd = -1;
        gClientGen++;
        gClientPeer[0] = '\0';
        gClientVbcableReady = false;
        gClientCaptureActive = false;
        gClientOtherCapture = false;
        gClientRequestedCapture = false;
        gPendantCaptureOwned = false;
        gPcStartPendingUntil = 0ULL;
        gPcStopGraceUntil = 0ULL;
        cancelPrewarmTimerLocked();
        if (wasPcBusy) {
            gPendingPendantStopSync = true;
        }
        reconcileCaptureLocked("client_disconnected");
        if (!gStreaming && gPendingPendantStopSync) {
            gPendingPendantStopSync = false;
            needPendantStop = true;
        }
        writeStatusFileLocked();
    }
    pthread_mutex_unlock(&gStateLock);
    if (needPendantStop) sendPendantStopDictationAsync();

    // Detach fd on gNetSendQueue BEFORE close(fd) so no queued send can touch a closed/reused fd.
    dispatch_sync(gNetSendQueue, ^{
        if (gActiveSendFd == fd && gActiveSendGen == myGen) {
            gActiveSendFd = -1;
        }
    });
    close(fd);
}

typedef struct {
    int fd;
    char peer[64];
} ClientThreadArg;

static void *clientThreadMain(void *arg) {
    ClientThreadArg *ca = (ClientThreadArg *)arg;
    handleClientLoop(ca->fd, ca->peer);
    free(ca);
    return NULL;
}

static void *acceptThreadMain(void *arg) {
    (void)arg;
    while (atomic_load(&gRunning)) {
        struct pollfd pfd = { .fd = gListenFd, .events = POLLIN, .revents = 0 };
        int r = poll(&pfd, 1, 1000);
        if (r <= 0) continue;

        struct sockaddr_in peerAddr;
        socklen_t peerLen = sizeof(peerAddr);
        int cfd = accept(gListenFd, (struct sockaddr *)&peerAddr, &peerLen);
        if (cfd < 0) continue;

        int nodelay = 1, keepalive = 1, nosigpipe = 1;
        setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));
        setsockopt(cfd, SOL_SOCKET, SO_KEEPALIVE, &keepalive, sizeof(keepalive));
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, sizeof(nosigpipe));
        struct timeval sndTv = { .tv_sec = 2, .tv_usec = 0 };
        setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &sndTv, sizeof(sndTv));

        ClientThreadArg *ca = (ClientThreadArg *)calloc(1, sizeof(ClientThreadArg));
        if (!ca) {
            close(cfd);
            continue;
        }
        ca->fd = cfd;
        char ipBuf[INET_ADDRSTRLEN] = "";
        inet_ntop(AF_INET, &peerAddr.sin_addr, ipBuf, sizeof(ipBuf));
        snprintf(ca->peer, sizeof(ca->peer), "%s:%u", ipBuf, (unsigned)ntohs(peerAddr.sin_port));

        pthread_t tid;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        if (pthread_create(&tid, &attr, clientThreadMain, ca) != 0) {
            close(cfd);
            free(ca);
        }
        pthread_attr_destroy(&attr);
    }
    return NULL;
}

static bool loadOrCreateToken(const char *path) {
    FILE *f = fopen(path, "r");
    if (f) {
        char buf[128] = {0};
        if (fgets(buf, sizeof(buf), f)) {
            size_t len = strlen(buf);
            while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r' || buf[len - 1] == ' ')) {
                buf[--len] = '\0';
            }
            if (len >= 32) {
                snprintf(gTokenHex, sizeof(gTokenHex), "%s", buf);
                fclose(f);
                return true;
            }
        }
        fclose(f);
    }

    uint8_t raw[32];
    arc4random_buf(raw, sizeof(raw));
    for (int i = 0; i < 32; i++) {
        snprintf(gTokenHex + i * 2, 3, "%02x", raw[i]);
    }
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return false;
    (void)write(fd, gTokenHex, 64);
    (void)write(fd, "\n", 1);
    close(fd);
    return true;
}

static dispatch_queue_t gRunWatchQ = NULL;

int main(int argc, char **argv) {
    @autoreleasepool {
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) {
                gListenPort = (uint16_t)atoi(argv[++i]);
            } else if (strcmp(argv[i], "--no-tcc-prompt") == 0) {
                gNoTccPrompt = true;
            } else if (strcmp(argv[i], "--no-rfcomm") == 0) {
                gNoRfcomm = true;
            }
        }

        signal(SIGPIPE, SIG_IGN);
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        signal(SIGUSR1, SIG_IGN);
        signal(SIGUSR2, SIG_IGN);

        dispatch_source_t sigTermSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigTermSrc, ^{
            logMsg("Received SIGTERM; initiating clean shutdown");
            atomic_store(&gRunning, false);
            CFRunLoopStop(CFRunLoopGetMain());
        });
        dispatch_resume(sigTermSrc);

        dispatch_source_t sigIntSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigIntSrc, ^{
            logMsg("Received SIGINT; initiating clean shutdown");
            atomic_store(&gRunning, false);
            CFRunLoopStop(CFRunLoopGetMain());
        });
        dispatch_resume(sigIntSrc);

        dispatch_source_t sigUsr1Src = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGUSR1, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigUsr1Src, ^{
            atomic_store(&gPendingSigUsr1Reopen, true);
        });
        dispatch_resume(sigUsr1Src);

        dispatch_source_t sigUsr2Src = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGUSR2, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigUsr2Src, ^{
            atomic_store(&gPendingSigUsr2Rearm, true);
        });
        dispatch_resume(sigUsr2Src);

        // Initialize AppKit / WindowServer connection before cursor setup so
        // _CGSDefaultConnection() and NSCursor attach cleanly (accessory policy = no Dock icon).
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

        NSString *appDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SoundcoreMicBridge"];
        [[NSFileManager defaultManager] createDirectoryAtPath:appDir withIntermediateDirectories:YES attributes:nil error:nil];

        NSString *tokenPath = [appDir stringByAppendingPathComponent:@"token"];
        NSString *statusPath = [appDir stringByAppendingPathComponent:@"status.json"];
        NSString *synergyPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Synergy/synergy.jsonl"];
        snprintf(gStatusPath, sizeof(gStatusPath), "%s", statusPath.fileSystemRepresentation);
        snprintf(gSynergyLogPath, sizeof(gSynergyLogPath), "%s", synergyPath.fileSystemRepresentation);

        if (!loadOrCreateToken(tokenPath.fileSystemRepresentation)) {
            logMsg("FATAL: could not load or create token at %s", tokenPath.fileSystemRepresentation);
            return 1;
        }

        if (pipe(gWakePipe) != 0) {
            logMsg("FATAL: pipe() failed");
            return 1;
        }
        fcntl(gWakePipe[0], F_SETFL, O_NONBLOCK);
        fcntl(gWakePipe[1], F_SETFL, O_NONBLOCK);

        // Clean non-blocking TCC startup checks (populate cached atomics outside gStateLock)
        refreshCachedAuthStatus();
        AVAuthorizationStatus initAuth = (AVAuthorizationStatus)atomic_load_explicit(&gCachedMicAuth, memory_order_acquire);
        CBManagerAuthorization initBt = (CBManagerAuthorization)atomic_load_explicit(&gCachedBtAuth, memory_order_acquire);
        bool initAx = atomic_load_explicit(&gCachedAxTrusted, memory_order_acquire);
        logMsg("Starting Soundcore Mic Bridge v4 on port %u (mic_auth=%ld bt_auth=%ld ax=%d)",
               (unsigned)gListenPort, (long)initAuth, (long)initBt, initAx ? 1 : 0);
        if (initAuth == AVAuthorizationStatusNotDetermined && !gNoTccPrompt) {
            gTccRequestedOnce = true;
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
                logMsg("Startup TCC microphone permission result: granted=%s", granted ? "YES" : "NO");
                refreshCachedAuthStatus();
                pthread_mutex_lock(&gStateLock);
                notifyClientStatusLocked(granted ? "ready" : "mic_permission_denied");
                pthread_mutex_unlock(&gStateLock);
            }];
        }
        if (!initAx && !gNoTccPrompt) {
            NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
            refreshCachedAuthStatus();
        }

        // Dedicated serial queues for non-blocking TCP sends, CoreAudio ops, and deferred capture timers
        gNetSendQueue = dispatch_queue_create("local.soundcore-mic-bridge.netsend",
                                              dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        gCaptureQueue = dispatch_queue_create("local.soundcore-mic-bridge.capture",
                                              dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        gAudioDevQueue = dispatch_queue_create("local.soundcore-mic-bridge.devices", DISPATCH_QUEUE_SERIAL);

        // Initialize Compositor Cursor Hide + no-AX global mouseDown fail-safe on main thread
        setupTransparentCursorOnMain();
        enableBackgroundCursorControlOnMain();
        gGlobalMouseMonitor = [NSEvent
            addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown)
                                          handler:^(NSEvent *event) {
                                              (void)event;
                                              if (isCursorOnPC() ||
                                                  gRemoteCursorSessionActive ||
                                                  gCursorHideCount > 0 ||
                                                  gCursorTimer != nil) {
                                                  int prev = atomic_exchange_explicit(&gCursorOnPC, 0, memory_order_acq_rel);
                                                  if (prev != 0) {
                                                      logMsg("Synergy cursor state -> Mac (global mouseDown failsafe)");
                                                      pthread_mutex_lock(&gStateLock);
                                                      writeStatusFileLocked();
                                                      pthread_mutex_unlock(&gStateLock);
                                                  }
                                                  restoreLocalCursorOnMain("global mouseDown failsafe");
                                              }
                                          }];
        logMsg("Global mouseDown failsafe monitor: %s", gGlobalMouseMonitor ? "ACTIVE" : "FAILED");

        // Start async kqueue VNODE Synergy log watcher (primes atomic gCursorOnPC synchronously)
        startSynergyLogWatcher();

        // Reconcile initial cursor state with synergy-core liveness and enforce cursor shield if on PC
        bool initCoreAlive = isSynergyCoreRunning();
        atomic_store_explicit(&gSynergyCoreAlive, initCoreAlive ? 1 : 0, memory_order_release);
        if (!initCoreAlive && isCursorOnPC()) {
            atomic_store_explicit(&gCursorOnPC, 0, memory_order_release);
        }
        syncRemoteCursorOnMain("startup");

        // Prime cached CoreAudio device state, register DeviceIsRunningSomewhere listener,
        // and enforce Mac DefaultInput policy (with AirPods btfo=1/tsco guard)
        AudioDeviceID initSoundcoreDev = kAudioObjectUnknown;
        pthread_mutex_lock(&gStateLock);
        refreshCachedSoundcoreDeviceLocked(true);
        initSoundcoreDev = gCachedSoundcoreDev;
        gWasSoundcoreOnline = (initSoundcoreDev != kAudioObjectUnknown);
        pthread_mutex_unlock(&gStateLock);
        dispatch_sync(gAudioDevQueue, ^{
            updateSoundcoreRunningListenerOnDevQueue(initSoundcoreDev);
            enforceDefaultInputPolicy("startup");
        });

        // Watch CoreAudio device list, DefaultInput, AND DefaultOutput changes
        // (Only modifies DefaultOutput to revert away from soundcore Work HFP speaker!)
        AudioObjectPropertyAddress devAddr = {
            kAudioHardwarePropertyDevices,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &devAddr, gAudioDevQueue, ^(UInt32 n, const AudioObjectPropertyAddress *addrs) {
            (void)n; (void)addrs;
            handleDevicesChanged();
        });
        AudioObjectPropertyAddress defInAddr = {
            kAudioHardwarePropertyDefaultInputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &defInAddr, gAudioDevQueue, ^(UInt32 n, const AudioObjectPropertyAddress *addrs) {
            (void)n; (void)addrs;
            enforceDefaultInputPolicy("default_input_changed");
        });
        AudioObjectPropertyAddress defOutAddr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &defOutAddr, gAudioDevQueue, ^(UInt32 n, const AudioObjectPropertyAddress *addrs) {
            (void)n; (void)addrs;
            enforceDefaultInputPolicy("default_output_changed");
        });

        // Arm Mac Typeless keyboard shortcut event tap on main RunLoop (zero TCC prompts when already trusted)
        ensureKeyboardEventTapOnMain();

        // 2s background housekeeping timer:
        // - Synergy log stat check (handles rotation/recreation) & synergy-core liveness failsafe
        // - 30s cached TCC/BT/AX auth refresh OUTSIDE gStateLock (zero TCC IPC under gStateLock)
        // - 6s throttled status-change check (rewrites status.json only on diff)
        gRunWatchQ = dispatch_queue_create("local.soundcore-mic-bridge.runwatch", DISPATCH_QUEUE_SERIAL);
        dispatch_source_t runTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gRunWatchQ);
        dispatch_source_set_timer(runTimer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, 250 * NSEC_PER_MSEC);
        __block uint32_t runWatchTick = 0;
        dispatch_source_set_event_handler(runTimer, ^{
            uint32_t tick = ++runWatchTick;
            if (gSynergyLogQ) {
                dispatch_async(gSynergyLogQ, ^{
                    refreshSynergyLogState();
                });
            }
            if (isCursorOnPC()) {
                bool alive = isSynergyCoreRunning();
                atomic_store_explicit(&gSynergyCoreAlive, alive ? 1 : 0, memory_order_release);
                if (!alive) {
                    setCursorOnPCState(0, "fail-safe: synergy-core not running");
                }
            }
            uint64_t now = nowMs();
            uint64_t lastAuthMs = atomic_load_explicit(&gLastAuthRefreshMs, memory_order_acquire);
            if (elapsedMs(now, lastAuthMs) >= 30000ULL) {
                refreshCachedAuthStatus();
            }
            if ((tick % 3U) == 0U) {
                pthread_mutex_lock(&gStateLock);
                writeStatusFileLocked();
                pthread_mutex_unlock(&gStateLock);
            }
        });
        dispatch_resume(runTimer);

        // Start lock-free audio sender thread
        pthread_t senderTid;
        pthread_create(&senderTid, NULL, audioSenderThread, NULL);

        // Create TCP listener socket
        gListenFd = socket(AF_INET, SOCK_STREAM, 0);
        if (gListenFd < 0) {
            logMsg("FATAL: socket() failed: %s", strerror(errno));
            return 1;
        }
        int one = 1;
        setsockopt(gListenFd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        setsockopt(gListenFd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

        struct sockaddr_in bindAddr = {0};
        bindAddr.sin_family = AF_INET;
        bindAddr.sin_port = htons(gListenPort);
        bindAddr.sin_addr.s_addr = htonl(getenv("SOUNDCORE_LAN") && strcmp(getenv("SOUNDCORE_LAN"), "1") == 0 ? INADDR_ANY : INADDR_LOOPBACK);

        if (bind(gListenFd, (struct sockaddr *)&bindAddr, sizeof(bindAddr)) != 0) {
            logMsg("FATAL: bind(:%u) failed: %s", (unsigned)gListenPort, strerror(errno));
            close(gListenFd);
            return 1;
        }
        if (listen(gListenFd, 4) != 0) {
            logMsg("FATAL: listen() failed: %s", strerror(errno));
            close(gListenFd);
            return 1;
        }

        pthread_t acceptTid;
        pthread_create(&acceptTid, NULL, acceptThreadMain, NULL);

        // Start RFCOMM pendant double-tap controller on main RunLoop
        if (!gNoRfcomm) {
            gPendantCtrl = [SoundcorePendantController new];
            [gPendantCtrl start];
        }

        pthread_mutex_lock(&gStateLock);
        writeStatusFileLocked();
        pthread_mutex_unlock(&gStateLock);
        logMsg("Listening on configured address, port %u (audio bridge + Synergy-aware pendant double-tap router)", (unsigned)gListenPort);

        // Run main RunLoop (drives IOBluetooth RFCOMM delegate + NSTimers + dispatch_main)
        while (atomic_load(&gRunning)) {
            @autoreleasepool {
                [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
            }
        }

        logMsg("Shutting down Soundcore Mic Bridge...");
        pthread_mutex_lock(&gStateLock);
        gShuttingDown = true;
        pthread_mutex_unlock(&gStateLock);
        atomic_store_explicit(&gCursorOnPC, 0, memory_order_release);
        if (gGlobalMouseMonitor) {
            [NSEvent removeMonitor:gGlobalMouseMonitor];
            gGlobalMouseMonitor = nil;
        }
        restoreLocalCursorOnMain("signal shutdown");
        dispatch_source_cancel(sigTermSrc);
        dispatch_source_cancel(sigIntSrc);
        dispatch_source_cancel(sigUsr1Src);
        teardownKeyboardEventTapOnMain();
        [gPendantCtrl stop];
        pthread_mutex_lock(&gStateLock);
        gRfcommConnected = false;
        gPendantHbWindowActive = false;
        gPendantFirstHbAcked = false;
        clearPendantMetadataLocked();
        pthread_mutex_unlock(&gStateLock);
        dispatch_source_cancel(runTimer);
        stopSynergyLogWatcher();
        dispatch_sync(gAudioDevQueue, ^{
            updateSoundcoreRunningListenerOnDevQueue(kAudioObjectUnknown);
        });
        close(gListenFd);
        dispatch_sync(gNetSendQueue, ^{
            if (gActiveSendFd >= 0) {
                shutdown(gActiveSendFd, SHUT_RDWR);
                gActiveSendFd = -1;
            }
        });
        pthread_mutex_lock(&gStateLock);
        gClientRequestedCapture = false;
        gPendantCaptureOwned = false;
        cancelPrewarmTimerLocked();
        reconcileCaptureLocked("shutdown");
        pthread_mutex_unlock(&gStateLock);
        pthread_join(acceptTid, NULL);
        pthread_join(senderTid, NULL);
        pthread_mutex_lock(&gStateLock);
        gShuttingDown = true;
        gRfcommConnected = false;
        gPendantHbWindowActive = false;
        gPendantFirstHbAcked = false;
        clearPendantMetadataLocked();
        if (gClientFd >= 0) {
            gClientFd = -1;
            gClientGen++;
        }
        gClientPeer[0] = '\0';
        gClientVbcableReady = false;
        gClientCaptureActive = false;
        gClientOtherCapture = false;
        gClientRequestedCapture = false;
        gPendantCaptureOwned = false;
        gStreaming = false;
        gPcStartPendingUntil = 0ULL;
        gPcStopGraceUntil = 0ULL;
        gMacStartPendingUntil = 0ULL;
        gMacCancelOnOpen = false;
        gMacStopGraceUntil = 0ULL;
        gMacStartDeferred = false;
        writeStatusFileLocked();
        pthread_mutex_unlock(&gStateLock);
        close(gWakePipe[0]);
        close(gWakePipe[1]);
    }
    return 0;
}
