#import "AudioBridge.h"
#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <AudioToolbox/AudioServices.h>
#include <dlfcn.h>
#include <errno.h>
#include <libproc.h>
#include <os/log.h>
#include <stdatomic.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#if !__has_feature(objc_arc)
#error Compile this file with ARC enabled
#endif

typedef OSStatus (*DuckFn)(AudioDeviceID, Float32, const AudioTimeStamp *, Float32);
typedef AudioStreamBasicDescription Format;
enum { maxSources = 512, maxFrames = 65536 };
static const UInt32 globalScope = kAudioObjectPropertyScopeGlobal;
static const UInt32 inputScope = kAudioObjectPropertyScopeInput;
static const UInt32 outputScope = kAudioObjectPropertyScopeOutput;
static const Float32 ramp = 0.075f;

// These are the only data shared with the real-time function. Its state has
// static lifetime, even when Core Audio is in the middle of a device reset.
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2, "lock-free atomics required");
static _Atomic(uint64_t) frames, faults;
static _Atomic(uint64_t) activeToken;
static _Atomic(uint32_t) renderingDevice, signalSeen;
static uint64_t generation;
enum { warmupFlag = 256 };
static uint32_t channelBuffers(const Format *format) {
    return (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 2 : 1;
}

static uint32_t stereoFrames(const AudioBufferList *list, uint32_t expectedBuffers) {
    if (!list || list->mNumberBuffers != expectedBuffers || (expectedBuffers != 1 && expectedBuffers != 2))
        return 0;
    const UInt32 channels = 2 / expectedBuffers;
    const UInt32 stride = channels * sizeof(Float32);
    const UInt32 n = list->mBuffers[0].mDataByteSize;
    if (!n || n % stride != 0 || n / stride > maxFrames) return 0;
    for (UInt32 i = 0; i < expectedBuffers; ++i) {
        const AudioBuffer *b = &list->mBuffers[i];
        if (!b->mData || (uintptr_t)b->mData % _Alignof(Float32) || b->mNumberChannels != channels ||
            b->mDataByteSize != n) return 0;
    }
    return n / stride;
}

// The aggregate has zero physical input streams and exactly one stereo tap.
// No buffer other than the validated tap may be interpreted as program audio.
static uint32_t copyStereo(const AudioBufferList *in, AudioBufferList *out, unsigned inCount, unsigned outCount) {
    uint32_t n = stereoFrames(in, inCount);
    if (!n || n != stereoFrames(out, outCount)) return 0;
    if (inCount == outCount) {
        for (UInt32 i = 0; i < inCount; ++i)
            memmove(out->mBuffers[i].mData, in->mBuffers[i].mData, in->mBuffers[i].mDataByteSize);
    } else if (inCount == 1) {
        const Float32 *src = in->mBuffers[0].mData;
        Float32 *left = out->mBuffers[0].mData, *right = out->mBuffers[1].mData;
        for (UInt32 i = 0; i < n; ++i) {
            left[i] = src[2*i];
            right[i] = src[2*i+1];
        }
    } else {
        const Float32 *left = in->mBuffers[0].mData, *right = in->mBuffers[1].mData;
        Float32 *dst = out->mBuffers[0].mData;
        for (UInt32 i = 0; i < n; ++i) {
            dst[2*i] = left[i];
            dst[2*i+1] = right[i];
        }
    }
    return n;
}

static int scanInput(const AudioBufferList *in) {
    bool active = false;
    for (UInt32 i = 0; i < in->mNumberBuffers; ++i) {
        const AudioBuffer *b = &in->mBuffers[i];
        const Float32 *src = b->mData;
        for (UInt32 j = 0; j < b->mDataByteSize / sizeof(Float32); ++j) {
            if (!__builtin_isfinite(src[j])) return -1;
            active |= src[j] != 0;
        }
    }
    return active ? 1 : 0;
}

static OSStatus render(AudioDeviceID device, const AudioTimeStamp *now, const AudioBufferList *in,
                       const AudioTimeStamp *inputTime, AudioBufferList *out,
                       const AudioTimeStamp *outputTime, void *context) {
    (void)now; (void)inputTime; (void)outputTime;
    const uintptr_t token = (uintptr_t)context;
    if (!token || token != atomic_load_explicit(&activeToken, memory_order_acquire) ||
        !device || device != atomic_load_explicit(&renderingDevice, memory_order_relaxed)) return noErr;
    // HAL guarantees zeroed output buffers on entry. An invalid input is never copied.
    const UInt32 inCount = (token >> 4) & 15, outCount = token & 15;
    UInt32 n = stereoFrames(in, inCount);
    const int signal = n ? scanInput(in) : -1;
    if (signal < 0) n = 0;
    if (n && !(token & warmupFlag)) n = copyStereo(in, out, inCount, outCount);
    if (token != atomic_load_explicit(&activeToken, memory_order_acquire)) return noErr;
    if (!n) {
        atomic_fetch_add_explicit(&faults, 1, memory_order_relaxed);
        atomic_store_explicit(&renderingDevice, 0, memory_order_release);
    } else {
        if (signal) atomic_store_explicit(&signalSeen, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&frames, n, memory_order_relaxed);
    }
    return noErr;
}

// Control queue only below this line.
static struct {
    AudioDeviceID output, aggregate;
    AudioObjectID tap;
    AudioDeviceIOProcID io;
    SystemSoundID prime;
    uint64_t updateToken;
    DuckFn duck;
    bool guardAttempted, held, startAttempted, running;
    double sampleRate;
    uintptr_t shape;
    uint64_t lastFrames, lastProgress;
} session;
static NSString *outputUID, *aggregateUID, *tapUID;
typedef NSDictionary<NSNumber *, NSArray *> SourceMap;
static SourceMap *sourceIdentities;
// Swift may still hold the pre-heartbeat plan. Do not accept recycled IDs
// or PIDs from that old plan until a fresh explicit update acknowledges it.
static SourceMap *retiredBeforeUpdate;
static int32_t lastStatus;

uint64_t SMFrames(void) { return atomic_load_explicit(&frames, memory_order_relaxed); }
uint64_t SMFaults(void) { return atomic_load_explicit(&faults, memory_order_relaxed); }
bool SMSignalSeen(void) { return atomic_load_explicit(&signalSeen, memory_order_relaxed) != 0; }
bool SMGuardHeld(void) { return session.held; }
bool SMHasPendingRetirements(void) { return retiredBeforeUpdate.count != 0; }
int32_t SMStatus(void) { return lastStatus; }
static DuckFn resolveDuck(void) { return (DuckFn)dlsym(RTLD_DEFAULT, "AudioDeviceDuck"); }
bool SMCanProtect(void) { return resolveDuck() != NULL; }
static uint64_t monotonicNS(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }

static bool readValue(AudioObjectID object, UInt32 selector, UInt32 scope, void *data, UInt32 size) {
    AudioObjectPropertyAddress key = { selector, scope, kAudioObjectPropertyElementMain };
    UInt32 n = size;
    return object && !AudioObjectGetPropertyData(object, &key, 0, NULL, &n, data) && n == size;
}

static bool numberIs(AudioObjectID object, UInt32 selector, UInt32 expected) {
    UInt32 result = 0;
    return readValue(object, selector, globalScope, &result, sizeof result) && result == expected;
}

static id ownedValue(AudioObjectID object, UInt32 selector, Class type) {
    CFTypeRef raw = NULL;
    if (!readValue(object, selector, globalScope, &raw, sizeof raw) || !raw) return nil;
    id value = CFBridgingRelease(raw);
    return [value isKindOfClass:type] ? value : nil;
}

static NSString *readString(AudioObjectID object, UInt32 selector) {
    NSString *s = ownedValue(object, selector, NSString.class);
    return s.length ? s : nil;
}

// A single stream permits one stereo buffer or a planar pair, never a second source.
static bool countIs(AudioObjectID object, UInt32 selector, UInt32 scope, UInt32 expected) {
    AudioObjectPropertyAddress key = { selector, scope, kAudioObjectPropertyElementMain };
    UInt32 n = 0;
    return object && !AudioObjectGetPropertyDataSize(object, &key, 0, NULL, &n) &&
           n == expected * sizeof(AudioObjectID);
}

static AudioObjectID onlyID(AudioObjectID object, UInt32 selector, UInt32 scope) {
    AudioObjectID value = 0;
    return countIs(object, selector, scope, 1) && readValue(object, selector, scope, &value, sizeof value)
           ? value : kAudioObjectUnknown;
}

static bool stereoFormat(Format f) {
    const UInt32 flags = f.mFormatFlags;
    const UInt32 packedFloat = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    return f.mFormatID == kAudioFormatLinearPCM && (flags & packedFloat) == packedFloat &&
           !(flags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsSignedInteger)) &&
           f.mChannelsPerFrame == 2 && f.mBitsPerChannel == 32 && f.mFramesPerPacket == 1 &&
           f.mBytesPerFrame == 2 * sizeof(Float32) / channelBuffers(&f) &&
           f.mBytesPerPacket == f.mBytesPerFrame && f.mSampleRate >= 8000 && f.mSampleRate <= 384000;
}

static bool streamFormat(AudioObjectID device, UInt32 scope, Format *out) {
    AudioObjectID stream = onlyID(device, kAudioDevicePropertyStreams, scope);
    return stream && readValue(stream, kAudioStreamPropertyVirtualFormat, globalScope, out, sizeof *out) &&
           stereoFormat(*out);
}

static bool physicalTransport(UInt32 kind) {
    switch (kind) {
        case kAudioDeviceTransportTypeBuiltIn: case kAudioDeviceTransportTypeUSB:
        case kAudioDeviceTransportTypePCI: case kAudioDeviceTransportTypeFireWire:
        case kAudioDeviceTransportTypeThunderbolt: case kAudioDeviceTransportTypeBluetooth:
        case kAudioDeviceTransportTypeBluetoothLE: case kAudioDeviceTransportTypeHDMI:
        case kAudioDeviceTransportTypeDisplayPort: return true;
        default: return false;
    }
}

static bool validOutput(AudioDeviceID device, NSString *uid, double *rate) {
    UInt32 transport = 0;
    Format f = {0};
    if (!uid.length || !numberIs(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, device) ||
        !numberIs(device, kAudioObjectPropertyClass, kAudioDeviceClassID) ||
        !numberIs(device, kAudioDevicePropertyDeviceIsAlive, 1) ||
        ![readString(device, kAudioDevicePropertyDeviceUID) isEqualToString:uid] ||
        !readValue(device, kAudioDevicePropertyTransportType, globalScope, &transport, sizeof transport) ||
        !physicalTransport(transport) || !countIs(device, kAudioDevicePropertyStreams, inputScope, 0) ||
        !streamFormat(device, outputScope, &f)) return false;
    *rate = f.mSampleRate;
    return true;
}

static bool excludedName(NSString *name) {
    if (!name.length) return true;
    NSString *lower = name.lowercaseString;
    NSString *own = NSBundle.mainBundle.bundleIdentifier.lowercaseString;
    if (own.length && ([lower isEqualToString:own] ||
                       [lower hasPrefix:[own stringByAppendingString:@"."]])) return true;
    for (NSString *part in @[@"facetime", @"avconferenc", @"incallservice", @"callservices",
                             @"com.apple.phone", @"com.apple.mobilephone", @"com.apple.callkit", @"com.apple.voip",
                             @"com.apple.telephony", @"com.apple.conversationkit", @"com.apple.relaycall",
                             @"com.apple.talkd", @"com.apple.messages", @"com.apple.ichat",
                             @"com.apple.shareplay", @"coreaudiod", @"audiohal", @"audiomxd",
                             @"audiomixer", @"audiocomponentregistrar", @"loopback", @"blackhole",
                             @"audiohijack", @"steadyaudio", @"steady-audio", @"steady audio"])
        if ([lower containsString:part]) return true;
    return [@[@"phone", @"mobilephone", @"talkd", @"callkit", @"conversationkit",
              @"relaycall", @"telephonyutilities", @"shareplay", @"messages", @"ichat"] containsObject:lower];
}

// The positive set is independent of microphone activity and playback state.
// Device + output-stream scoping, not process-level input filtering, bounds the
// tap. An idle process can therefore be included before its first notification.
static NSArray *identity(AudioObjectID source) {
    pid_t pid = 0;
    if (!numberIs(source, kAudioObjectPropertyClass, kAudioProcessClassID) ||
        !readValue(source, kAudioProcessPropertyPID, globalScope, &pid, sizeof pid) ||
        pid <= 1 || pid == getpid()) return nil;
    AudioObjectPropertyAddress key = { kAudioHardwarePropertyTranslatePIDToProcessObject, globalScope, 0 };
    AudioObjectID reverse = 0;
    UInt32 size = sizeof reverse;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &key, sizeof pid, &pid, &size, &reverse) ||
        size != sizeof reverse || reverse != source) return nil;

    NSString *bundle = readString(source, kAudioProcessPropertyBundleID);
    if (excludedName(bundle)) return nil;
    struct proc_bsdinfo info = {0};
    errno = 0;
    int bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info);
    // App Sandbox may withhold BSD process metadata. The HAL identity,
    // reverse lookup and private speaker-only tap scope remain mandatory.
    if (bytes <= 0 && (errno == EPERM || errno == EACCES)) return @[@(pid), bundle];
    if (bytes != sizeof info || info.pbi_pid != (uint32_t)pid || !info.pbi_start_tvsec) return nil;
    NSString *name = [NSString stringWithUTF8String:info.pbi_name[0] ? info.pbi_name : info.pbi_comm];
    if (excludedName(name)) return nil;
    return @[@(pid), bundle, name, @(info.pbi_start_tvsec), @(info.pbi_start_tvusec)];
}

static bool validSources(SourceMap *snapshots) {
    if (snapshots.count == 0) return false;
    for (NSNumber *source in snapshots)
        if (![snapshots[source] isEqual:identity(source.unsignedIntValue)]) return false;
    return true;
}

static bool preservesSelection(SourceMap *previous, SourceMap *next) {
    if (!previous.count || next.count < previous.count) return false;
    for (NSNumber *key in previous)
        if (![previous[key] isEqual:next[key]]) return false;
    return true;
}

static int32_t collectSources(const uint32_t *ids, uint32_t count, SourceMap **out) {
    if (!ids || !count || count > maxSources) return SM_BAD_ARGUMENT;
    NSMutableDictionary *snapshots = [NSMutableDictionary dictionaryWithCapacity:count];
    for (uint32_t i = 0; i < count; ++i) {
        if (!ids[i] || snapshots[@(ids[i])]) return SM_BAD_ARGUMENT;
        NSArray *snapshot = identity(ids[i]);
        if (!snapshot) return SM_UNSAFE_PROCESS;
        snapshots[@(ids[i])] = snapshot;
    }
    *out = snapshots.copy;
    return SM_OK;
}

bool SMEligibleSource(uint32_t output, uint32_t source) {
    @autoreleasepool { return output && source && identity(source) != nil; }
}

static int32_t errorFor(OSStatus status, int32_t stage) {
#ifndef SM_OFFLINE_TESTS
    os_log_error(OS_LOG_DEFAULT, "Steady audio setup: stage=%{public}d status=%{public}d", stage, (int)status);
#endif
    // These errors concern access in general. Inconclusive silence is not denial.
    if (status == kAudioDevicePermissionsError || status == 'perm' || status == -10847 ||
        status == kAudio_FilePermissionError) return SM_PERMISSION_ERROR;
    return stage;
}

// macOS may add the bundle IDs of the selected processes to the descriptor
// it returns. Some daemons have no metadata in the returned descriptor.
// Each returned name must be selected and may occur at most once per process.
// Input descriptors never request bundles. The exact process IDs are mandatory.
static bool matchesBundleMetadata(NSArray<NSString *> *bundles, bool readback, SourceMap *expectedSources) {
    if (!bundles.count) return true;
    if (!readback || bundles.count > expectedSources.count) return false;
    NSCountedSet *expected = [NSCountedSet set];
    for (NSArray *snapshot in expectedSources.allValues) {
        if (snapshot.count < 2 || ![snapshot[1] isKindOfClass:NSString.class] ||
            ![snapshot[1] length]) return false;
        [expected addObject:snapshot[1]];
    }
    for (NSString *bundle in bundles) {
        if (![bundle isKindOfClass:NSString.class] || ![expected countForObject:bundle]) return false;
        [expected removeObject:bundle];
    }
    return true;
}

// Static reason strings and format numbers only. Never log process, device,
// bundle or tap identities. This is strictly a control-queue diagnostic.
#define TAP_CHECK(test, reason) do { if (!(test)) { \
    os_log_error(OS_LOG_DEFAULT, "Steady tap validation: " reason " readback=%{public}d warmup=%{public}d", \
                 readback, warmup); return false; } } while (0)
static bool sameSelection(CATapDescription *desc, SourceMap *expectedSources, bool warmup, bool readback) {
    TAP_CHECK(desc != nil, "missing description");
    TAP_CHECK(desc.privateTap, "not private");
    TAP_CHECK(!desc.exclusive, "exclusive selection");
    TAP_CHECK(!desc.mono, "mono selection");
    TAP_CHECK(desc.muteBehavior == (warmup ? CATapUnmuted : CATapMutedWhenTapped), "mute behavior mismatch");
    TAP_CHECK(expectedSources.count, "empty source list");
    TAP_CHECK(desc.processes.count == expectedSources.count, "source count mismatch");
    TAP_CHECK([[NSSet setWithArray:desc.processes] isEqualToSet:[NSSet setWithArray:expectedSources.allKeys]],
              "source set mismatch");
    if (@available(macOS 26.0, *)) {
        TAP_CHECK(!desc.processRestoreEnabled, "process restoration enabled");
        TAP_CHECK(matchesBundleMetadata(desc.bundleIDs, readback, expectedSources), "unexpected bundle selection");
    }
    TAP_CHECK(!desc.mixdown, "scoped tap returned a mixdown");
    TAP_CHECK([desc.deviceUID isEqualToString:outputUID], "device scope mismatch");
    TAP_CHECK([desc.stream isEqual:@0], "stream index missing or changed");
    return true;
}

static bool validTapFormat(bool warmup) {
    const bool readback = true;
    TAP_CHECK(tapUID.length, "missing requested tap identity");
    TAP_CHECK(numberIs(session.tap, kAudioObjectPropertyClass, kAudioTapClassID), "tap class mismatch");
    TAP_CHECK([readString(session.tap, kAudioTapPropertyUID) isEqualToString:tapUID], "tap identity mismatch");
    Format f = {0};
    TAP_CHECK(readValue(session.tap, kAudioTapPropertyFormat, globalScope, &f, sizeof f), "format unavailable");
    if (!stereoFormat(f) || f.mSampleRate != session.sampleRate) {
        os_log_error(OS_LOG_DEFAULT, "Steady tap validation: format pcm=%{public}d flags=%{public}u channels=%{public}u bits=%{public}u frameBytes=%{public}u packetBytes=%{public}u packetFrames=%{public}u rateMatches=%{public}d",
                     f.mFormatID == kAudioFormatLinearPCM, f.mFormatFlags, f.mChannelsPerFrame,
                     f.mBitsPerChannel, f.mBytesPerFrame, f.mBytesPerPacket, f.mFramesPerPacket,
                     f.mSampleRate == session.sampleRate);
        return false;
    }
    return true;
}
#undef TAP_CHECK

static bool validTap(bool warmup) {
    if (!validTapFormat(warmup)) return false;
    CATapDescription *actual = ownedValue(session.tap, kAudioTapPropertyDescription, CATapDescription.class);
    return sameSelection(actual, sourceIdentities, warmup, true);
}

// Never use a process-wide mixdown. Other device playback from the same
// process must stay on the route chosen by the user.
static CATapDescription *speakerTap(SourceMap *sources, bool warmup, NSUUID *uuid) {
    if (!sources.count || !outputUID.length || !uuid ||
        ![CATapDescription instancesRespondToSelector:@selector(initWithProcesses:andDeviceUID:withStream:)])
        return nil;
    CATapDescription *desc = [[CATapDescription alloc] initWithProcesses:sources.allKeys
                                                           andDeviceUID:outputUID withStream:0];
    desc.name = @"Steady media";
    desc.UUID = uuid;
    desc.privateTap = YES;
    desc.exclusive = NO;
    desc.muteBehavior = warmup ? CATapUnmuted : CATapMutedWhenTapped;
    if (@available(macOS 26.0, *)) {
        desc.processRestoreEnabled = NO;
        desc.bundleIDs = @[];
    }
    return sameSelection(desc, sources, warmup, false) ? desc : nil;
}

static int32_t createTap(bool warmup) {
    if (!validSources(sourceIdentities)) return SM_UNSAFE_PROCESS;
    CATapDescription *desc = speakerTap(sourceIdentities, warmup, NSUUID.UUID);
    if (!desc) return SM_INVALID_TAP;
    tapUID = desc.UUID.UUIDString;
    AudioObjectID created = 0;
    OSStatus status = AudioHardwareCreateProcessTap(desc, &created);
    if (status || !created) return errorFor(status, SM_TAP_CREATE_ERROR);
    session.tap = created;
    return validTap(warmup) ? SM_OK : SM_INVALID_TAP;
}

#define AGG_CHECK(test, reason) do { if (!(test)) { \
    if (report) os_log_error(OS_LOG_DEFAULT, "Steady aggregate validation: " reason); \
    return false; } } while (0)
static bool aggregateShape(uintptr_t *shape, bool report) {
    AudioDeviceID agg = session.aggregate;
    AGG_CHECK(aggregateUID.length, "missing requested aggregate identity");
    AGG_CHECK(numberIs(agg, kAudioObjectPropertyClass, kAudioAggregateDeviceClassID), "class mismatch");
    AGG_CHECK([readString(agg, kAudioDevicePropertyDeviceUID) isEqualToString:aggregateUID], "identity mismatch");
    AGG_CHECK(numberIs(agg, kAudioDevicePropertyDeviceIsAlive, 1), "not alive");
    AGG_CHECK([readString(agg, kAudioAggregateDevicePropertyMainSubDevice) isEqualToString:outputUID],
              "main output mismatch");
    AGG_CHECK(onlyID(agg, kAudioAggregateDevicePropertyActiveSubDeviceList, globalScope) == session.output,
              "active output mismatch");
    AGG_CHECK(countIs(agg, kAudioAggregateDevicePropertySubTapList, globalScope, 1), "active tap count mismatch");
    NSArray *devices = ownedValue(agg, kAudioAggregateDevicePropertyFullSubDeviceList, NSArray.class);
    NSArray *taps = ownedValue(agg, kAudioAggregateDevicePropertyTapList, NSArray.class);
    NSDictionary *composition = ownedValue(agg, kAudioAggregateDevicePropertyComposition, NSDictionary.class);
    AGG_CHECK([composition[@kAudioAggregateDeviceIsPrivateKey] isEqual:@1], "private flag missing");
    AGG_CHECK([devices isEqualToArray:@[outputUID]], "subdevice mismatch");
    AGG_CHECK([taps isEqualToArray:@[tapUID]], "tap identity mismatch");

    Format in = {0}, out = {0};
    AGG_CHECK(countIs(session.output, kAudioDevicePropertyStreams, inputScope, 0), "physical input detected");
    AGG_CHECK(streamFormat(agg, inputScope, &in), "tap stream format mismatch");
    AGG_CHECK(streamFormat(agg, outputScope, &out), "speaker stream format mismatch");
    AGG_CHECK(in.mSampleRate == session.sampleRate && out.mSampleRate == session.sampleRate,
              "sample rate mismatch");
    *shape = (channelBuffers(&in) << 4) | channelBuffers(&out);
    return true;
}
#undef AGG_CHECK

static int32_t createAggregate(void) {
    aggregateUID = [@"local.steady.private." stringByAppendingString:NSUUID.UUID.UUIDString];
    NSDictionary *speaker = @{ @kAudioSubDeviceUIDKey: outputUID, @kAudioSubDeviceDriftCompensationKey: @NO };
    NSDictionary *tap = @{
        @kAudioSubTapUIDKey: tapUID,
        @kAudioSubTapDriftCompensationKey: @YES,
        @kAudioSubTapDriftCompensationQualityKey: @(kAudioAggregateDriftCompensationMaxQuality)
    };
    NSDictionary *config = @{
        @kAudioAggregateDeviceUIDKey: aggregateUID,
        @kAudioAggregateDeviceNameKey: @"Steady private output",
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceIsStackedKey: @NO,
        @kAudioAggregateDeviceMainSubDeviceKey: outputUID,
        @kAudioAggregateDeviceSubDeviceListKey: @[speaker],
        @kAudioAggregateDeviceTapListKey: @[tap],
        @kAudioAggregateDeviceTapAutoStartKey: @NO
    };
    AudioDeviceID created = 0;
    OSStatus status = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)config, &created);
    if (status || !created) return errorFor(status, SM_AGGREGATE_CREATE_ERROR);
    session.aggregate = created;
    // HAL may publish the aggregate before the sub-tap stream becomes visible.
    for (int i = 0; i < 24; ++i) {
        if (aggregateShape(&session.shape, i == 23)) return SM_OK;
        usleep(5000);
    }
    return SM_INVALID_AGGREGATE;
}

static bool routeUnchanged(void) {
    double current = 0;
    return validOutput(session.output, outputUID, &current) && current == session.sampleRate;
}

// A failed read is not evidence that an object disappeared. HAL documents a
// successful UID translation returning kAudioObjectUnknown as the absence case.
// Never follow a UID to a different numeric ID when issuing a cleanup operation.
typedef enum { resourceUncertain, resourceOwned, resourceGone } ResourceState;
static ResourceState classifyResource(bool matches, OSStatus status, UInt32 bytes, AudioObjectID resolved) {
    if (matches) return resourceOwned;
    return status == noErr && bytes == sizeof resolved && resolved == kAudioObjectUnknown
           ? resourceGone : resourceUncertain;
}

static ResourceState resourceState(AudioObjectID object, NSString *uid, UInt32 expectedClass) {
    if (!object || !uid.length) return resourceUncertain;
    const bool tap = expectedClass == kAudioTapClassID;
    UInt32 selector = tap ? kAudioTapPropertyUID : kAudioDevicePropertyDeviceUID;
    NSString *actual = readString(object, selector);
    if ([actual isEqualToString:uid]) {
        return numberIs(object, kAudioObjectPropertyClass, expectedClass) ? resourceOwned : resourceUncertain;
    }
    AudioObjectPropertyAddress key = { tap ? kAudioHardwarePropertyTranslateUIDToTap :
                                           kAudioHardwarePropertyTranslateUIDToDevice, globalScope, 0 };
    CFStringRef requested = (__bridge CFStringRef)uid;
    AudioObjectID resolved = kAudioObjectUnknown;
    UInt32 bytes = sizeof resolved;
    OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &key, sizeof requested,
                                                 &requested, &bytes, &resolved);
    return classifyResource(false, status, bytes, resolved);
}

static ResourceState aggregateState(void) {
    return resourceState(session.aggregate, aggregateUID, kAudioAggregateDeviceClassID);
}

static void releaseGuard(void) {
    if (!session.guardAttempted) return;
    ResourceState output = resourceState(session.output, outputUID, kAudioDeviceClassID);
    if (output == resourceOwned) {
        if (session.duck(session.output, 1.0f, NULL, ramp) == noErr) output = resourceGone;
        else output = resourceState(session.output, outputUID, kAudioDeviceClassID);
    }
    if (output == resourceGone) {
        session.guardAttempted = false;
        session.held = false;
    }
}

static void closeAggregate(void) {
    if (!session.aggregate) return;
    ResourceState state = aggregateState();
    if (state == resourceOwned && session.io && session.startAttempted) {
        if (AudioDeviceStop(session.aggregate, session.io) == noErr) session.startAttempted = false;
        state = aggregateState();
    }
    if (state == resourceOwned && session.io) {
        if (AudioDeviceDestroyIOProcID(session.aggregate, session.io) == noErr) {
            session.io = NULL;
            session.startAttempted = false;
        }
        state = aggregateState();
    }
    if (state == resourceOwned) {
        if (AudioHardwareDestroyAggregateDevice(session.aggregate) == noErr) state = resourceGone;
        else state = aggregateState();
    }
    if (state == resourceGone) {
        session.startAttempted = false;
        session.io = NULL;
        session.aggregate = 0;
        aggregateUID = nil;
    }
}

// Keep callback contexts as opaque generations with static atomic state.
// Neither a late notification nor a delayed completion can mark a later
// generation as completed. Only the serial control queue creates tickets.
static _Atomic(uint64_t) pendingUpdate, pendingPrime;
static uint64_t nextTicket;
static const AudioObjectPropertyAddress descriptionKey = {
    kAudioTapPropertyDescription, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
};

static OSStatus onDescriptionChange(AudioObjectID object, UInt32 count,
                                    const AudioObjectPropertyAddress *keys, void *context) {
    (void)object;
    for (UInt32 i = 0; i < count; ++i) {
        if (keys[i].mSelector == kAudioTapPropertyDescription) {
            uint64_t expected = (uintptr_t)context;
            atomic_compare_exchange_strong(&pendingUpdate, &expected, 0);
            break;
        }
    }
    return noErr;
}

static bool unregisterUpdate(void) {
    if (!session.updateToken) return true;
    if (resourceState(session.tap, tapUID, kAudioTapClassID) != resourceOwned ||
        AudioObjectRemovePropertyListener(session.tap, &descriptionKey, onDescriptionChange,
                                          (void *)(uintptr_t)session.updateToken)) return false;
    atomic_store(&pendingUpdate, 0);
    session.updateToken = 0;
    return true;
}

static bool disposePrime(void) {
    if (session.prime && AudioServicesDisposeSystemSoundID(session.prime)) return false;
    session.prime = 0;
    atomic_store(&pendingPrime, 0);
    return true;
}

static void closeTap(void) {
    if (!session.tap) return;
    ResourceState state = resourceState(session.tap, tapUID, kAudioTapClassID);
    if (state == resourceOwned && session.updateToken) {
        unregisterUpdate();
        state = resourceState(session.tap, tapUID, kAudioTapClassID);
    }
    if (state == resourceOwned) {
        if (AudioHardwareDestroyProcessTap(session.tap) == noErr) state = resourceGone;
        else state = resourceState(session.tap, tapUID, kAudioTapClassID);
    }
    if (state == resourceGone) {
        session.tap = 0;
        session.updateToken = 0;
        atomic_store(&pendingUpdate, 0);
        tapUID = nil;
    }
}

static bool teardown(void) {
    session.running = false;
    atomic_store_explicit(&activeToken, 0, memory_order_release);
    atomic_store_explicit(&renderingDevice, 0, memory_order_release);
    // Retain ambiguous handles for a later cleanup attempt. A transient HAL
    // reconnection must not strand an obsolete request or touch a new client.
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        if (attempt) usleep(15000);
        disposePrime();
        closeAggregate();
        releaseGuard();
        closeTap();
        if (!session.aggregate && !session.io && !session.guardAttempted && !session.tap && !session.prime) {
            tapUID = nil;
            aggregateUID = nil;
            return true;
        }
    }
    return false;
}

static int32_t stopWithStatus(int32_t reason) {
    if (!teardown()) reason = SM_CLEANUP_ERROR;
    if (!session.guardAttempted && !session.tap && !session.aggregate && !session.io && !session.prime) {
        memset(&session, 0, sizeof session);
        outputUID = nil;
    }
    sourceIdentities = nil;
    retiredBeforeUpdate = nil;
    lastStatus = reason;
    return reason;
}

void SMStop(void) {
    @autoreleasepool { stopWithStatus(lastStatus == SM_CLEANUP_ERROR ? SM_OK : lastStatus); }
}

static void resetCounters(void) {
    atomic_store(&frames, 0);
    atomic_store(&faults, 0);
    atomic_store(&signalSeen, 0);
}

// Exact bundled mono PCM fixture: 48 kHz, signed 24 bit, 135 ms. Each
// four-sample cycle is [0, 4, 0, -4]. No other sound can be substituted.
static const uint8_t primeHeader[] = {
    0x52,0x49,0x46,0x46,0x14,0x4c,0,0, 0x57,0x41,0x56,0x45,0x66,0x6d,0x74,0x20,
    0x10,0,0,0,1,0,1,0,0x80,0xbb,0,0,0x80,0x32,2,0,3,0,0x18,0,0x64,0x61,0x74,0x61,
    0xf0,0x4b,0,0
};
static const uint8_t primeCycle[] = {0,0,0,4,0,0,0,0,0,0xfc,0xff,0xff};
enum { primeSize = sizeof primeHeader + 1620 * sizeof primeCycle };
static bool validPrime(NSData *data) {
    if (data.length != primeSize || memcmp(data.bytes, primeHeader, sizeof primeHeader)) return false;
    const uint8_t *bytes = data.bytes;
    for (size_t i = sizeof primeHeader; i < primeSize; i += sizeof primeCycle)
        if (memcmp(bytes + i, primeCycle, sizeof primeCycle)) return false;
    return true;
}

static bool selectedSystemSound(SourceMap *sources) {
    for (NSArray *value in sources.allValues)
        if (value.count >= 2 && [value[1] isEqual:@"systemsoundserverd"]) return true;
    return false;
}

static bool defaultSystemRoute(void) {
    return numberIs(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultSystemOutputDevice, session.output);
}

typedef struct {
    double deadline;
    SMMayRun predicate;
} StartGate;

static bool authorized(const StartGate *gate) {
    return gate && gate->predicate && gate->predicate(session.output, gate->deadline);
}

// At most one attempt per stage. A separate live calibration is necessary
// because its private tap is created after the unmuted tap is destroyed.
static bool startPrime(bool warmup, const StartGate *gate) {
    if (!selectedSystemSound(sourceIdentities) || !defaultSystemRoute() || session.prime) return false;
    NSURL *url = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"Prime.wav"];
    if (!url.isFileURL) return false;
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil];
    if (![attrs[NSFileType] isEqual:NSFileTypeRegular] || [attrs[NSFileSize] unsignedIntegerValue] != primeSize ||
        !validPrime([NSData dataWithContentsOfURL:url options:0 error:nil])) return false;
    SystemSoundID sound = 0;
    if (AudioServicesCreateSystemSoundID((__bridge CFURLRef)url, &sound) || !sound ||
        sound == kSystemSoundID_UserPreferredAlert || sound == kSystemSoundID_FlashScreen ||
        sound == kSystemSoundID_Vibrate) return false;
    session.prime = sound;
    UInt32 isUI = 1;
    if (AudioServicesSetProperty(kAudioServicesPropertyIsUISound, sizeof sound, &sound,
                                 sizeof isUI, &isUI) || !routeUnchanged() || !validSources(sourceIdentities) ||
        !validTap(warmup) || !defaultSystemRoute() || !authorized(gate) || SMSignalSeen() || SMFaults()) {
        disposePrime();
        return false;
    }
    const uint64_t ticket = ++nextTicket;
    atomic_store(&pendingPrime, ticket);
    AudioServicesPlaySystemSoundWithCompletion(sound, ^{
        uint64_t expected = ticket;
        atomic_compare_exchange_strong(&pendingPrime, &expected, 0);
    });
    return true;
}

static bool correctShape(void) {
    uintptr_t actual = 0;
    return aggregateShape(&actual, true) && actual == session.shape;
}

static int32_t awaitPlayback(bool warmup, const StartGate *gate) {
    const uint64_t start = monotonicNS();
    uint64_t nextCheck = start, issued = 0, drainStarted = 0, drainFrame = 0;
    bool attempted = false, draining = false;
    for (;;) {
        if (SMFaults()) return SM_INVALID_BUFFERS;
        uint64_t now = monotonicNS();
        uint64_t elapsed = now - start;
        if (!issued && SMSignalSeen() && SMFrames()) break;
        if (elapsed >= (warmup ? 1500000000ull : 750000000ull)) {
            if (!SMFrames()) return SM_NO_PROGRESS;
            return warmup ? SM_AWAITING_SIGNAL : SM_LIVE_UNVERIFIED;
        }
        if (now >= nextCheck) {
            if (!authorized(gate)) return SM_SESSION_ENDED;
            if (!routeUnchanged() || (issued && !defaultSystemRoute())) return SM_ROUTE_CHANGED;
            if (!validSources(sourceIdentities)) return SM_UNSAFE_PROCESS;
            nextCheck = now + 100000000ull;
        }
        if (!attempted && elapsed >= 60000000ull && !SMSignalSeen() && SMFrames()) {
            attempted = true;
            if (startPrime(warmup, gate)) issued = monotonicNS();
        } else if (issued && !draining && !atomic_load(&pendingPrime) && now - issued >= 135000000ull) {
            // The completion is sent even if playback failed. It is only a
            // drain boundary. We also require real data delivered by the tap.
            if (!disposePrime()) return SM_CLEANUP_ERROR;
            drainStarted = now;
            drainFrame = SMFrames();
            draining = true;
        } else if (draining && now - drainStarted >= 100000000ull &&
                   SMFrames() - drainFrame >= (uint64_t)(session.sampleRate * 0.1) && SMSignalSeen()) {
            // Keep frame counters monotone. The pilot or simultaneous user
            // audio during its short drain must not be reported as playback.
            atomic_store_explicit(&signalSeen, 0, memory_order_relaxed);
            break;
        }
        usleep(4000);
    }
    if (SMFaults()) return SM_INVALID_BUFFERS;
    if (!authorized(gate)) return SM_SESSION_ENDED;
    if (!routeUnchanged() || (issued && !defaultSystemRoute())) return SM_ROUTE_CHANGED;
    if (!validSources(sourceIdentities)) return SM_UNSAFE_PROCESS;
    if (!validTap(warmup)) return SM_INVALID_TAP;
    if (!correctShape()) return SM_INVALID_AGGREGATE;
    return SM_OK;
}

static int32_t begin(bool warmup, const StartGate *gate) {
    if (!authorized(gate)) return SM_SESSION_ENDED;
    int32_t result = createTap(warmup);
    if (!authorized(gate)) return SM_SESSION_ENDED;
    if (result != SM_OK) return result;
    result = createAggregate();
    if (!authorized(gate)) return SM_SESSION_ENDED;
    if (result != SM_OK) return result;
    // Core Audio can reuse an aggregate object ID. A callback queued by the
    // previous registration carries a different generation even in that case.
    uintptr_t token = (++generation << 9) | session.shape | (warmup ? warmupFlag : 0);
    AudioDeviceIOProcID registered = NULL;
    OSStatus registeredStatus = AudioDeviceCreateIOProcID(session.aggregate, render, (void *)token, &registered);
    if (registeredStatus || !registered) return errorFor(registeredStatus, SM_IO_REGISTER_ERROR);
    session.io = registered;

    // Recheck after all potentially slow operations, including permission UI.
    if (!routeUnchanged()) return SM_ROUTE_CHANGED;
    if (!validSources(sourceIdentities)) return SM_UNSAFE_PROCESS;
    if (!validTap(warmup)) return SM_INVALID_TAP;
    if (!correctShape()) return SM_INVALID_AGGREGATE;
    if (!authorized(gate)) return SM_SESSION_ENDED;
    if (!warmup) {
        session.guardAttempted = true;
        OSStatus requested = session.duck(session.output, 0.999f, NULL, ramp);
        if (requested) return SM_GUARD_ERROR;
        session.held = true;
    }
    if (!authorized(gate)) return SM_SESSION_ENDED;
    OSStatus started = AudioDeviceStart(session.aggregate, session.io);
    session.startAttempted = started == noErr;
    // AudioDeviceStart may itself suspend for permission. No callback can
    // inspect samples or replay anything until this postflight succeeds.
    if (!authorized(gate)) return SM_SESSION_ENDED;
    if (started) return errorFor(started, SM_IO_START_ERROR);
    if (!routeUnchanged() || !correctShape()) return SM_ROUTE_CHANGED;
    if (!validSources(sourceIdentities)) return SM_UNSAFE_PROCESS;
    if (!validTap(warmup)) return SM_INVALID_TAP;
    if (!authorized(gate)) return SM_SESSION_ENDED;
    atomic_store_explicit(&renderingDevice, session.aggregate, memory_order_release);
    atomic_store_explicit(&activeToken, token, memory_order_release);
    result = awaitPlayback(warmup, gate);
    if (result != SM_OK) return result;
    session.lastFrames = SMFrames();
    session.lastProgress = monotonicNS();
    session.running = !warmup;
    return SM_OK;
}

int32_t SMStart(uint32_t outputID, const uint32_t *processObjectIDs, uint32_t count,
                double trialDeadline, SMMayRun mayRun) {
    @autoreleasepool {
        if (stopWithStatus(SM_OK)) return SM_CLEANUP_ERROR;
        resetCounters();
        if (!outputID || !processObjectIDs || !count || count > maxSources)
            return stopWithStatus(SM_BAD_ARGUMENT);
        session.output = outputID;
        const StartGate gate = {trialDeadline, mayRun};
        if (!authorized(&gate)) return stopWithStatus(SM_SESSION_ENDED);
        session.duck = resolveDuck();
        if (!session.duck) return stopWithStatus(SM_GUARD_UNAVAILABLE);
        outputUID = readString(outputID, kAudioDevicePropertyDeviceUID);
        if (!validOutput(outputID, outputUID, &session.sampleRate)) return stopWithStatus(SM_UNSUPPORTED_OUTPUT);
        SourceMap *snapshots = nil;
        int32_t validation = collectSources(processObjectIDs, count, &snapshots);
        if (validation) return stopWithStatus(validation);
        sourceIdentities = snapshots;
        // Permission, route and source identity may have changed since the
        // previous session. Establish signal without muting on every attempt.
        int32_t warm = begin(true, &gate);
        bool closed = teardown();
        resetCounters();
        if (!closed) return stopWithStatus(SM_CLEANUP_ERROR);
        if (warm != SM_OK) return stopWithStatus(warm);
        if (!routeUnchanged()) return stopWithStatus(SM_ROUTE_CHANGED);
        int32_t result = begin(false, &gate);
        if (result != SM_OK) return stopWithStatus(result);
        lastStatus = SM_OK;
        return SM_OK;
    }
}

// Reconcile a changing process set without granting access to replacement
// clients. HAL can remove a dead process from the tap before its next poll.
typedef NSDictionary<NSNumber *, NSNumber *> PIDMap;
static PIDMap *processInventory(void) {
    const AudioObjectPropertyAddress key = { kAudioHardwarePropertyProcessObjectList, globalScope, 0 };
    UInt32 size = 0, after = 0;
    AudioObjectID ids[4096];
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &key, 0, NULL, &size) ||
        !size || size > sizeof ids || size % sizeof *ids) return nil;
    UInt32 actual = size;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &key, 0, NULL, &actual, ids) ||
        actual != size) return nil;
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithCapacity:size / sizeof *ids];
    for (size_t i = 0; i < size / sizeof *ids; ++i) {
        pid_t pid = 0;
        if (!ids[i] || result[@(ids[i])] ||
            !readValue(ids[i], kAudioProcessPropertyPID, globalScope, &pid, sizeof pid) || pid <= 0)
            return nil;
        result[@(ids[i])] = @(pid);
    }
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &key, 0, NULL, &after) ||
        after != size) return nil;
    return result.copy;
}

static bool confirmsDepartures(PIDMap *live, SourceMap *departed, SourceMap *requested) {
    if (!live.count || !departed.count || !requested.count) return false;
    NSSet *currentPIDs = [NSSet setWithArray:live.allValues];
    for (NSNumber *key in departed)
        if (live[key] || [currentPIDs containsObject:departed[key].firstObject]) return false;
    for (NSNumber *key in requested)
        if (![live[key] isEqual:requested[key].firstObject]) return false;
    return true;
}

static SourceMap *survivorsOf(SourceMap *old, SourceMap *requested, SourceMap **departed) {
    NSMutableDictionary *kept = [NSMutableDictionary dictionary], *gone = [NSMutableDictionary dictionary];
    NSMutableSet *oldPIDs = [NSMutableSet set];
    for (NSNumber *key in old) {
        [oldPIDs addObject:old[key].firstObject];
        if (!requested[key]) gone[key] = old[key];
        else if ([old[key] isEqual:requested[key]]) kept[key] = old[key];
        else return nil;
    }
    for (NSNumber *key in requested)
        if (!old[key] && [oldPIDs containsObject:requested[key].firstObject]) return nil;
    if (!kept.count) return nil;
    *departed = gone.copy;
    return kept.copy;
}

static bool checkedDescriptor(SourceMap *expected) {
    if (!validTapFormat(false)) return false;
    CATapDescription *desc = ownedValue(session.tap, kAudioTapPropertyDescription, CATapDescription.class);
    return sameSelection(desc, expected, false, true);
}

static int32_t reconcileDepartures(SourceMap *requested, SourceMap *survivors, SourceMap *departed) {
    if (!departed.count) return SM_OK;
    for (int attempt = 0; attempt < 2; ++attempt) {
        if (attempt) usleep(10000);
        if (!confirmsDepartures(processInventory(), departed, requested) || !validSources(requested))
            return SM_UNSAFE_PROCESS;
        if (!routeUnchanged() || !correctShape()) return SM_ROUTE_CHANGED;
        if (!checkedDescriptor(survivors)) return SM_INVALID_TAP;
    }
    sourceIdentities = survivors;
    return SM_OK;
}

// Only an ordinary heartbeat can discover departures independently. During
// explicit updates both checks must match the full plan supplied by Swift.
static int32_t checkSelection(bool allowDepartures) {
    bool identitiesMatch = validSources(sourceIdentities);
    if (!validTapFormat(false)) return SM_INVALID_TAP;
    CATapDescription *desc = ownedValue(session.tap, kAudioTapPropertyDescription, CATapDescription.class);
    NSArray<NSNumber *> *ids = desc.processes;
    if (ids.count == sourceIdentities.count) {
        if (!identitiesMatch) return SM_UNSAFE_PROCESS;
        return sameSelection(desc, sourceIdentities, false, true) ? SM_OK : SM_INVALID_TAP;
    }
    if (!allowDepartures || session.updateToken || !ids.count || ids.count >= sourceIdentities.count)
        return SM_INVALID_TAP;

    // Derive a strict subset from previously verified identities only. An
    // unreadable client, a different process, or an unexpected tap is never
    // accepted solely because one object lookup failed.
    NSMutableDictionary *retained = [NSMutableDictionary dictionaryWithCapacity:ids.count];
    for (NSNumber *key in ids) {
        if (![key isKindOfClass:NSNumber.class] || !sourceIdentities[key] || retained[key])
            return SM_INVALID_TAP;
        retained[key] = sourceIdentities[key];
    }
    SourceMap *survivors = retained.copy;
    if (!sameSelection(desc, survivors, false, true)) return SM_INVALID_TAP;
    NSMutableDictionary *departed = sourceIdentities.mutableCopy;
    [departed removeObjectsForKeys:survivors.allKeys];
    int32_t result = reconcileDepartures(survivors, survivors, departed);
    if (result != SM_OK) return result;
    [departed addEntriesFromDictionary:retiredBeforeUpdate ?: @{}];
    retiredBeforeUpdate = departed.copy;
    return SM_OK;
}

static int32_t checkHealth(bool allowDepartures) {
    if (!session.running) return SM_BAD_ARGUMENT;
    if (SMFaults()) return SM_INVALID_BUFFERS;
    if (!session.held) return SM_GUARD_ERROR;
    if (!routeUnchanged()) return SM_ROUTE_CHANGED;
    int32_t reason = checkSelection(allowDepartures);
    if (reason != SM_OK) return reason;
    if (!correctShape()) return SM_INVALID_AGGREGATE;
    if (SMFaults()) return SM_INVALID_BUFFERS;
    uint64_t n = SMFrames(), now = monotonicNS();
    if (n != session.lastFrames) {
        session.lastFrames = n;
        session.lastProgress = now;
    } else if (now - session.lastProgress > 750000000ull) return SM_NO_PROGRESS;
    return SM_OK;
}

bool SMIsHealthy(void) {
    @autoreleasepool {
        if (!session.running) return false;
        int32_t reason = checkHealth(true);
        if (reason == SM_OK) return true;
        stopWithStatus(reason);
        return false;
    }
}

static bool reusesRetiredSource(SourceMap *requested) {
    if (!retiredBeforeUpdate.count) return false;
    NSMutableSet *pids = [NSMutableSet setWithCapacity:retiredBeforeUpdate.count];
    for (NSNumber *key in retiredBeforeUpdate) {
        if (requested[key]) return true;
        [pids addObject:retiredBeforeUpdate[key].firstObject];
    }
    for (NSArray *snapshot in requested.allValues)
        if ([pids containsObject:snapshot.firstObject]) return true;
    return false;
}

static int32_t awaitUpdate(SourceMap *next) {
    const uint64_t started = monotonicNS();
    uint64_t confirmedAt = 0, framesAtConfirmation = 0, nextIdentityCheck = started;
    bool sawNew = false;
    // Only the exact prior set and then the exact requested set are valid.
    // A HAL notification by itself is never considered proof of the new set.
    for (;;) {
        if (SMFaults()) return SM_INVALID_BUFFERS;
        if (!session.held || !session.running) return SM_GUARD_ERROR;
        if (!routeUnchanged()) return SM_ROUTE_CHANGED;
        if (!validTapFormat(false)) return SM_INVALID_TAP;
        CATapDescription *desc = ownedValue(session.tap, kAudioTapPropertyDescription, CATapDescription.class);
        bool newSize = desc.processes.count == next.count;
        if ((!newSize && sawNew) ||
            !sameSelection(desc, newSize ? next : sourceIdentities, false, true))
            return SM_INVALID_TAP;
        sawNew |= newSize;
        uint64_t now = monotonicNS();
        if (now >= nextIdentityCheck) {
            if (!validSources(next)) return SM_UNSAFE_PROCESS;
            if (!correctShape()) return SM_INVALID_AGGREGATE;
            nextIdentityCheck = now + 60000000ull;
        }
        if (newSize && !atomic_load(&pendingUpdate)) {
            if (!confirmedAt) {
                confirmedAt = now;
                framesAtConfirmation = SMFrames();
            } else if (now - confirmedAt >= 10000000ull && SMFrames() > framesAtConfirmation) {
                if (!validSources(next)) return SM_UNSAFE_PROCESS;
                if (!correctShape()) return SM_INVALID_AGGREGATE;
                return SM_OK;
            }
        }
        if (now - started > 500000000ull) {
            os_log_error(OS_LOG_DEFAULT, "Steady update timeout: notification=%{public}d selection=%{public}d",
                         !atomic_load(&pendingUpdate), sawNew);
            return SM_SOURCE_UPDATE_TIMEOUT;
        }
        usleep(5000);
    }
}

static int32_t applyAdditions(SourceMap *next) {
    if (!preservesSelection(sourceIdentities, next)) return SM_UNSAFE_PROCESS;
    if (next.count == sourceIdentities.count) return SM_OK;
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:tapUID];
    __attribute__((objc_precise_lifetime)) CATapDescription *desc = speakerTap(next, false, uuid);
    if (!desc || ![desc.UUID.UUIDString isEqualToString:tapUID]) return SM_INVALID_TAP;
    Boolean writable = false;
    OSStatus err = AudioObjectIsPropertySettable(session.tap, &descriptionKey, &writable);
    if (err || !writable) return errorFor(err, SM_SOURCE_UPDATE_FAILED);
    const uint64_t ticket = ++nextTicket;
    err = AudioObjectAddPropertyListener(session.tap, &descriptionKey, onDescriptionChange, (void *)(uintptr_t)ticket);
    if (err) return errorFor(err, SM_SOURCE_UPDATE_FAILED);
    session.updateToken = ticket;
    if (!validSources(next)) return SM_UNSAFE_PROCESS;
    if (!routeUnchanged()) return SM_ROUTE_CHANGED;
    if (!correctShape()) return SM_INVALID_AGGREGATE;
    if (!validTap(false)) return SM_INVALID_TAP;
    CFTypeRef value = (__bridge CFTypeRef)desc;
    atomic_store(&pendingUpdate, ticket);
    err = AudioObjectSetPropertyData(session.tap, &descriptionKey, 0, NULL, sizeof value, &value);
    if (err) return errorFor(err, SM_SOURCE_UPDATE_FAILED);
    int32_t result = awaitUpdate(next);
    if (result != SM_OK) return result;
    if (!unregisterUpdate()) return SM_SOURCE_UPDATE_FAILED;
    sourceIdentities = next;
    return SM_OK;
}

int32_t SMUpdateSources(uint32_t outputID, const uint32_t *ids, uint32_t count) {
    @autoreleasepool {
        if (!session.running || !outputID || !ids || !count || count > maxSources)
            return stopWithStatus(SM_BAD_ARGUMENT);
        if (session.output != outputID || !routeUnchanged()) return stopWithStatus(SM_ROUTE_CHANGED);
        SourceMap *requested = nil, *departed = nil;
        int32_t result = collectSources(ids, count, &requested);
        if (result != SM_OK) return stopWithStatus(result);
        if (reusesRetiredSource(requested)) return stopWithStatus(SM_UNSAFE_PROCESS);
        SourceMap *survivors = survivorsOf(sourceIdentities, requested, &departed);
        if (!survivors) return stopWithStatus(SM_UNSAFE_PROCESS);
        result = reconcileDepartures(requested, survivors, departed);
        if (result != SM_OK) return stopWithStatus(result);
        result = checkHealth(false);
        if (result != SM_OK) return stopWithStatus(result);
        result = applyAdditions(requested);
        if (result != SM_OK) return stopWithStatus(result);
        result = checkHealth(false);
        if (result != SM_OK) return stopWithStatus(result);
        retiredBeforeUpdate = nil;
        return SM_OK;
    }
}

#ifdef SM_OFFLINE_TESTS
// Synthetic fixtures only. No HAL discovery, tap, guard or audio device I/O.
#define CHECK(expr) do { if (!(expr)) return __LINE__; } while (0)
typedef struct { UInt32 count; AudioBuffer data[2]; } StereoFixture;
_Static_assert(offsetof(StereoFixture, data) == offsetof(AudioBufferList, mBuffers), "buffer layout");

static bool expiredSession(uint32_t speaker, double deadline) { (void)speaker; (void)deadline; return false; }

int SMOfflineSelfTest(void) {
    @autoreleasepool {
        CHECK(!session.running && !session.aggregate && !session.tap && !session.guardAttempted);
        CHECK(classifyResource(true, noErr, 4, 99) == resourceOwned);
        CHECK(classifyResource(false, noErr, 4, 0) == resourceGone);
        CHECK(classifyResource(false, noErr, 4, 80) == resourceUncertain);
        CHECK(classifyResource(false, noErr, 0, 0) == resourceUncertain);
        CHECK(classifyResource(false, kAudioHardwareBadObjectError, 4, 0) == resourceUncertain);
        lastStatus = SM_CLEANUP_ERROR;
        SMStop();
        CHECK(SMStatus() == SM_OK);
        CHECK(SMStart(0, NULL, 0, 0, NULL) == SM_BAD_ARGUMENT && !SMGuardHeld() && !SMIsHealthy());
        SMStop(); SMStop();
        CHECK(SMStatus() == SM_BAD_ARGUMENT && !SMFrames() && !SMFaults());
        uint32_t synthetic = 51;
        CHECK(SMStart(20, &synthetic, 1, 0, NULL) == SM_SESSION_ENDED && !SMGuardHeld());
        CHECK(SMStart(20, &synthetic, 1, 1, expiredSession) == SM_SESSION_ENDED && !SMGuardHeld());
        CHECK(errorFor(kAudioDevicePermissionsError, SM_TAP_CREATE_ERROR) == SM_PERMISSION_ERROR);
        CHECK(errorFor(kAudioHardwareIllegalOperationError, SM_TAP_CREATE_ERROR) == SM_TAP_CREATE_ERROR);
        sourceIdentities = @{@10: @[@100, @"test.music"], @11: @[@101, @"test.music"],
                             @12: @[@102, @"test.video"]};
        NSArray *unique = @[@"test.video", @"test.music"];
        NSArray *byProcess = @[@"test.music", @"test.video", @"test.music"];
        NSArray *wrongCounts = @[@"test.video", @"test.video", @"test.music"];
        NSArray *unexpected = @[@"test.music", @"test.other"];
        CHECK(matchesBundleMetadata(@[], false, sourceIdentities) && matchesBundleMetadata(@[], true, sourceIdentities));
        CHECK(!matchesBundleMetadata(unique, false, sourceIdentities) && !matchesBundleMetadata(byProcess, false, sourceIdentities));
        CHECK(matchesBundleMetadata(unique, true, sourceIdentities) && matchesBundleMetadata(byProcess, true, sourceIdentities));
        CHECK(!matchesBundleMetadata(wrongCounts, true, sourceIdentities) && !matchesBundleMetadata(unexpected, true, sourceIdentities));
        CHECK(matchesBundleMetadata(@[@"test.music"], true, sourceIdentities));
        sourceIdentities = @{@10: @[@100, @"test.music"]};
        CHECK(matchesBundleMetadata(@[@"test.music"], true, sourceIdentities));
        CHECK(!matchesBundleMetadata(@[@"test.other"], true, sourceIdentities));
        sourceIdentities = nil;
        for (NSString *s in @[@"com.apple.FaceTime", @"com.apple.avconferenced",
                              @"com.apple.MobilePhone", @"Phone", @"com.apple.MacInCallService",
                              @"com.apple.callservicesd", @"com.apple.coreaudiod", @""])
            CHECK(excludedName(s));
        for (NSString *s in @[@"com.apple.voip", @"com.apple.SharePlay", @"com.apple.ConversationKit",
                              @"com.apple.TelephonyUtilities", @"com.apple.relaycall", @"com.apple.iChat",
                              @"com.apple.Messages", @"local.saleh.SteadyAudio.Helper", @"AudioComponentRegistrar",
                              @"AudioMixer", @"audioHAL", @"audiomxd", @"Loopback", @"BlackHole"])
            CHECK(excludedName(s));
        for (NSString *s in @[@"com.spotify.client", @"org.example.voip", @"com.apple.VoiceMemos",
                              @"com.apple.Siri", @"com.apple.VoiceOver", @"com.apple.SystemUIServer",
                              @"systemsoundserverd", @"com.apple.controlcenter", @"com.apple.accessibility",
                              @"com.google.Chrome", @"com.apple.PowerChime", @"com.apple.Safari",
                              @"com.hnc.Discord", @"us.zoom.xos"])
            CHECK(!excludedName(s));
        CHECK(SMUpdateSources(0, NULL, 0) == SM_BAD_ARGUMENT && !SMGuardHeld());

        SourceMap *one = @{@1: @[@21, @"music"]};
        SourceMap *both = @{@1: @[@21, @"music"], @2: @[@22, @"systemsoundserverd"]};
        SourceMap *next = @{@1: @[@21, @"music"], @3: @[@23, @"chat"]};
        SourceMap *recycledID = @{@1: @[@24, @"music"], @2: @[@22, @"systemsoundserverd"]};
        SourceMap *recycledPID = @{@1: @[@21, @"music"], @3: @[@22, @"other"]};
        SourceMap *noSurvivors = @{@3: @[@23, @"chat"]};
        SourceMap *gone = nil;
        CHECK(preservesSelection(one, both) && preservesSelection(one, one));
        CHECK(!preservesSelection(both, one) && !preservesSelection(both, recycledID));
        CHECK(!survivorsOf(both, recycledID, &gone) && !survivorsOf(both, recycledPID, &gone));
        CHECK(!survivorsOf(one, noSurvivors, &gone));
        CHECK([survivorsOf(both, next, &gone) isEqual:one] && gone.count == 1);
        PIDMap *clean = @{@1:@21, @3:@23, @7:@44};
        PIDMap *stillHere = @{@1:@21, @3:@23, @2:@22};
        PIDMap *oldID = @{@1:@21, @3:@23, @2:@98};
        PIDMap *oldPID = @{@1:@21, @3:@23, @90:@22};
        PIDMap *otherOwner = @{@1:@99, @3:@23};
        CHECK(confirmsDepartures(clean, gone, next));
        CHECK(!confirmsDepartures(nil, gone, next) && !confirmsDepartures(@{}, gone, next));
        CHECK(!confirmsDepartures(stillHere, gone, next) && !confirmsDepartures(oldID, gone, next));
        CHECK(!confirmsDepartures(oldPID, gone, next) && !confirmsDepartures(otherOwner, gone, next));
        CHECK(!selectedSystemSound(one) && selectedSystemSound(both));
        SourceMap *simulator = @{@6: @[@30, @"systemsoundserverd.simulator"]};
        CHECK(!selectedSystemSound(simulator));
        NSMutableData *fixture = [NSMutableData dataWithBytes:primeHeader length:sizeof primeHeader];
        for (int i = 0; i < 1620; ++i) [fixture appendBytes:primeCycle length:sizeof primeCycle];
        CHECK(fixture.length == 19484 && validPrime(fixture));
        ((uint8_t *)fixture.mutableBytes)[primeSize - 2] ^= 1;
        CHECK(!validPrime(fixture));
        fixture.length = 12;
        CHECK(!validPrime(fixture) && !validPrime(nil));
        // A prior generation must not acknowledge a new asynchronous change.
        atomic_store(&pendingUpdate, 4);
        onDescriptionChange(42, 1, &descriptionKey, (void *)(uintptr_t)3);
        CHECK(atomic_load(&pendingUpdate) == 4);
        onDescriptionChange(42, 1, &descriptionKey, (void *)(uintptr_t)4);
        CHECK(!atomic_load(&pendingUpdate));
        CHECK(physicalTransport(kAudioDeviceTransportTypeBuiltIn));
        CHECK(!physicalTransport(kAudioDeviceTransportTypeVirtual));
        CHECK(!physicalTransport(kAudioDeviceTransportTypeAggregate));
        Format f = { .mSampleRate=48000, .mFormatID=kAudioFormatLinearPCM,
                     .mFormatFlags=kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                     .mBytesPerPacket=8, .mFramesPerPacket=1, .mBytesPerFrame=8,
                     .mChannelsPerFrame=2, .mBitsPerChannel=32 };
        CHECK(stereoFormat(f));
        f.mChannelsPerFrame = 1;
        CHECK(!stereoFormat(f));
        f.mChannelsPerFrame = 2;
        f.mFormatFlags |= kAudioFormatFlagIsNonInterleaved;
        f.mBytesPerPacket = f.mBytesPerFrame = 4;
        CHECK(stereoFormat(f));
        f.mSampleRate = 0;
        CHECK(!stereoFormat(f));

        Float32 data[] = {0, -0.25f, 0, 0.375f, 0, -0.5f, 0, 1};
        Float32 packed[8] = {0}, left[4] = {0}, right[4] = {0}, l2[4] = {0}, r2[4] = {0};
        StereoFixture a = {1, {{2, sizeof data, data}}};
        StereoFixture b = {1, {{2, sizeof packed, packed}}};
        StereoFixture c = {2, {{1, sizeof left, left}, {1, sizeof right, right}}};
        StereoFixture d = {2, {{1, sizeof l2, l2}, {1, sizeof r2, r2}}};
        AudioBufferList *in = (AudioBufferList *)&a, *out = (AudioBufferList *)&b;
        AudioBufferList *split = (AudioBufferList *)&c, *second = (AudioBufferList *)&d;
        CHECK(copyStereo(in, split, 1, 2) == 4 && left[1] == 0 && right[1] == data[3]);
        CHECK(copyStereo(split, second, 2, 2) == 4 && !memcmp(right, r2, sizeof r2));
        CHECK(copyStereo(second, out, 2, 1) == 4 && !memcmp(data, packed, sizeof data));
        CHECK(copyStereo(in, out, 1, 1) == 4 && !memcmp(data, packed, sizeof data));
        CHECK(scanInput(second) == 1);
        CHECK(!copyStereo(NULL, out, 1, 1) && !copyStereo(in, NULL, 1, 1));
        CHECK(!copyStereo(split, out, 1, 1) && !copyStereo(in, split, 1, 1));
        d.data[1].mDataByteSize -= 4;
        CHECK(!copyStereo(second, out, 2, 1));
        d.data[1].mDataByteSize = sizeof r2;
        d.data[1].mData = NULL;
        CHECK(!copyStereo(second, out, 2, 1));
        a.data[0].mDataByteSize = 7;
        CHECK(!copyStereo(in, out, 1, 1));
        a.data[0].mDataByteSize = sizeof data;

        memset(packed, 0, sizeof packed);
        const uintptr_t warm = 0x311, live = 0x411;
        atomic_store(&renderingDevice, 42);
        atomic_store(&activeToken, warm);
        render(42, NULL, in, NULL, out, NULL, (void *)warm);
        CHECK(SMFrames() == 4 && SMSignalSeen() && !SMFaults() && scanInput(out) == 0);
        resetCounters();
        atomic_store(&activeToken, live);
        render(42, NULL, in, NULL, out, NULL, (void *)warm);
        render(43, NULL, in, NULL, out, NULL, (void *)live);
        CHECK(!SMFrames() && !SMSignalSeen() && !SMFaults() && scanInput(out) == 0);
        render(42, NULL, in, NULL, out, NULL, (void *)live);
        CHECK(SMFrames() == 4 && SMSignalSeen() && !SMFaults() && !memcmp(data, packed, sizeof data));
        memset(data, 0, sizeof data);
        render(42, NULL, in, NULL, out, NULL, (void *)live);
        CHECK(SMFrames() == 8 && SMSignalSeen() && !SMFaults() && scanInput(out) == 0);
        data[0] = __builtin_nanf("");
        render(42, NULL, in, NULL, out, NULL, (void *)live);
        CHECK(SMFaults() == 1 && SMFrames() == 8 && scanInput(out) == 0);
        data[0] = 0.5f;
        render(42, NULL, in, NULL, out, NULL, (void *)live);
        CHECK(SMFrames() == 8 && scanInput(out) == 0);
        atomic_store(&renderingDevice, 42);
        render(42, NULL, split, NULL, out, NULL, (void *)live);
        CHECK(SMFrames() == 8 && SMFaults() == 2 && scanInput(out) == 0);
        atomic_store(&activeToken, 0);
        atomic_store(&renderingDevice, 0);
        resetCounters();
        lastStatus = SM_OK;
        return 0;
    }
}
#ifdef SM_OFFLINE_MAIN
#include <stdio.h>
int main(void) {
    int line = SMOfflineSelfTest();
    if (line) fprintf(stderr, "AudioBridge offline check failed at line %d\n", line);
    else puts("AudioBridge offline checks passed");
    return line ? 1 : 0;
}
#endif
#endif
