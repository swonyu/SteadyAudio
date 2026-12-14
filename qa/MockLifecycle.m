// Offline lifecycle harness. Compile this translation unit alone and link
// only Foundation. The audio APIs are replaced with in-memory fixtures or
// aborting stubs. Never compile this file into the application.
// xcrun clang -std=gnu17 -O1 -fobjc-arc -fsanitize=address,undefined -mmacosx-version-min=15.0 -framework Foundation MockLifecycle.m -o MockLifecycle
#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <AudioToolbox/AudioServices.h>
#include <dlfcn.h>
#include <libproc.h>
#include <errno.h>
#include <assert.h>
#include <stdio.h>
#include <os/log.h>
@interface TestTap : NSObject
@property(copy) NSString *deviceUID,*name;
@property(copy) NSArray *processes,*bundleIDs;
@property(copy) NSUUID *UUID;
@property(copy) NSNumber *stream;
@property BOOL mono,privateTap,exclusive,mixdown,processRestoreEnabled;
@property CATapMuteBehavior muteBehavior;
-(instancetype)initWithProcesses:(NSArray *)ids andDeviceUID:(NSString *)uid withStream:(NSInteger)i;
@end
@implementation TestTap
-(instancetype)initWithProcesses:(NSArray *)ids andDeviceUID:(NSString *)uid withStream:(NSInteger)i {
 self=[super init]; if(self){ self.processes=ids; self.deviceUID=uid; self.stream=@(i); } return self;
}
@end
typedef const AudioObjectPropertyAddress *Key;
static OSStatus fakeRead(UInt32,Key,UInt32,const void*,UInt32*,void*);
static OSStatus fakeSize(UInt32,Key,UInt32,const void*,UInt32*);
static OSStatus fakeSet(UInt32,Key,UInt32,const void*,UInt32,const void*);
static OSStatus fakeListen(UInt32,Key,AudioObjectPropertyListenerProc,void*);
static OSStatus fakeRemove(UInt32,Key,AudioObjectPropertyListenerProc,void*);
static OSStatus fakeDuck(UInt32,Float32,const AudioTimeStamp*,Float32);
static int fakeBSD(pid_t p,int kind,uint64_t arg,void *out,int size){
 (void)p;(void)kind;(void)arg;(void)out;(void)size; errno=EPERM;return -1;
}
static OSStatus fakeGone(UInt32 id);
static OSStatus createTestTap(TestTap*,AudioObjectID*);
static OSStatus createTestAggregate(CFDictionaryRef,AudioObjectID*);
static OSStatus installTestIO(AudioDeviceID,AudioDeviceIOProc,void*,AudioDeviceIOProcID*);
static OSStatus startTestIO(AudioDeviceID,AudioDeviceIOProcID);
#define CATapDescription TestTap
#define proc_pidinfo fakeBSD
#define AudioObjectGetPropertyData fakeRead
#define AudioObjectGetPropertyDataSize fakeSize
#define AudioObjectSetPropertyData fakeSet
#define AudioObjectIsPropertySettable(a,b,c) ((*(c)=true),0)
#define AudioObjectAddPropertyListener fakeListen
#define AudioObjectRemovePropertyListener fakeRemove
#define AudioHardwareDestroyAggregateDevice fakeGone
#define AudioHardwareDestroyProcessTap fakeGone
#define AudioDeviceStop(a,b) 0
#define AudioDeviceDestroyIOProcID(a,b) 0
#define AudioDeviceStart startTestIO
#define AudioDeviceCreateIOProcID installTestIO
#define AudioHardwareCreateAggregateDevice createTestAggregate
#define AudioHardwareCreateProcessTap createTestTap
#define AudioServicesCreateSystemSoundID(...) (abort(),-1)
#define AudioServicesDisposeSystemSoundID(...) (abort(),-1)
#define AudioServicesSetProperty(a,b,c,d,e) ((void)(e),abort(),-1)
#define AudioServicesPlaySystemSoundWithCompletion(...) abort()
#define dlsym(a,b) ((void*)fakeDuck)
#undef os_log_error
static inline void fakeLog(const char *format, ...) { (void)format; }
#define os_log_error(log, ...) fakeLog(__VA_ARGS__)
#import "../steady/AudioBridge.m"
static TestTap *current, *waiting;
static AudioObjectPropertyListenerProc callback;
static void *ticketData;
static int scenario, afterSet, listReads, setCalls, unregisterCalls, destroyCalls,releaseCalls;
static bool departed, outputChanged;
enum { speaker=20, tap=30, agg=40, prim=51, added=52, wrong=53, unrelated=61 };
static int holdCalls, liveStarts, warmStarts, inspectedFrames;
static bool gateOpen;
static AudioDeviceIOProc testIO;
static void *testContext;
static OSStatus fakeDuck(UInt32 id,Float32 value,const AudioTimeStamp*t,Float32 r){
    assert(id == speaker && !t && r == ramp);
    if (value == 0.999f) {
        ++holdCalls;
        if (scenario == 13) gateOpen = false;
    } else {
        assert(value == 1.0f);
        ++releaseCalls;
    }
    return 0;
}
static OSStatus createTestTap(TestTap *desc, AudioObjectID *created) {
    assert(desc.privateTap && !desc.exclusive && !desc.mixdown && !desc.processRestoreEnabled);
    assert(desc.processes.count == 1 && [desc.processes[0] isEqual:@(prim)]);
    current = desc;
    *created = tap;
    if ((scenario == 11 && desc.muteBehavior == CATapUnmuted) ||
        (scenario == 12 && desc.muteBehavior == CATapMutedWhenTapped)) gateOpen = false;
    return 0;
}
static OSStatus createTestAggregate(CFDictionaryRef cf, AudioObjectID *created) {
    NSDictionary *properties = (__bridge NSDictionary *)cf;
    assert([properties[@kAudioAggregateDeviceUIDKey] isEqual:aggregateUID]);
    assert([properties[@kAudioAggregateDeviceIsPrivateKey] boolValue]);
    assert([properties[@kAudioAggregateDeviceMainSubDeviceKey] isEqual:outputUID]);
    assert([properties[@kAudioAggregateDeviceTapListKey] count] == 1);
    *created = agg;
    return 0;
}
static OSStatus installTestIO(AudioDeviceID device, AudioDeviceIOProc io, void *context, AudioDeviceIOProcID *assigned) {
    assert(device == agg);
    testIO = io;
    testContext = context;
    *assigned = io;
    return 0;
}
static void sendSyntheticFrames(bool audible) {
    Float32 data[8]={0,0,0,0,0,0,0,0}, output[8]={0};
    if (audible) data[1] = -0.2f;
    AudioBufferList input = {1, {{2, sizeof data, data}}}, result = {1, {{2,sizeof output,output}}};
    AudioTimeStamp timestamp = {0};
    testIO(agg,&timestamp,&input,&timestamp,&result,&timestamp,testContext);
    if (output[1]) {
        assert(gateOpen && current.muteBehavior == CATapMutedWhenTapped && output[1] == data[1]);
        ++inspectedFrames;
    }
}
static OSStatus startTestIO(AudioDeviceID device, AudioDeviceIOProcID proc) {
    assert(device == agg && proc == testIO);
    if (current.muteBehavior == CATapUnmuted) ++warmStarts;
    else {
        ++liveStarts;
        if (scenario == 14) gateOpen = false;
    }
    // Simulate a callback inside a blocked start, before renewed permission.
    assert(!atomic_load(&activeToken));
    sendSyntheticFrames(true);
    assert(!SMFrames() && !SMSignalSeen());
    return 0;
}
static bool trialGate(uint32_t device, double deadline) {
    assert(device == speaker && deadline == 100);
    if (gateOpen && atomic_load(&activeToken)) {
        if (scenario == 17 && !liveStarts) gateOpen = false;
        else if (scenario != 16 || !liveStarts)
            sendSyntheticFrames(scenario != 15 || !liveStarts);
    }
    return gateOpen;
}
static OSStatus fakeGone(UInt32 id){ assert(id==agg||id==tap);destroyCalls++;return 0; }
static OSStatus fakeListen(UInt32 id, Key key,AudioObjectPropertyListenerProc proc,void *ctx){
 assert(id==tap && key->mSelector==kAudioTapPropertyDescription && !callback); callback=proc;ticketData=ctx;return 0;
}
static OSStatus fakeRemove(UInt32 id, Key key,AudioObjectPropertyListenerProc proc,void *ctx){
 assert(id==tap && key->mSelector==kAudioTapPropertyDescription && callback==proc && ticketData==ctx);
 callback=NULL;ticketData=NULL;unregisterCalls++;return 0;
}
static OSStatus fakeSet(UInt32 id,Key key,UInt32 size,const void*q,UInt32 n,const void*v){
 assert(id==tap && key->mSelector==kAudioTapPropertyDescription && callback && size==0);
 setCalls++;
 if(scenario==1)return kAudioHardwareIllegalOperationError;
 waiting=(__bridge TestTap *)*(CFTypeRef*)v;
 assert(waiting && !waiting.exclusive && !waiting.mixdown && waiting.privateTap && !waiting.bundleIDs.count && waiting.processes.count==2);
 assert([waiting.UUID.UUIDString isEqual:tapUID] && [waiting.deviceUID isEqual:outputUID] && waiting.stream.intValue==0);
 return 0;
}
static OSStatus fakeSize(UInt32 id,Key key,UInt32 size,const void*q,UInt32 *n){
 if(key->mSelector==kAudioHardwarePropertyProcessObjectList)*n=departed && scenario!=23 && scenario!=24 ? 4:8;
 else if(key->mSelector==kAudioDevicePropertyStreams && id==speaker && key->mScope==inputScope)*n=0;
 else *n=4;
 return 0;
}
static OSStatus fakeRead(UInt32 object, Key key,UInt32 size,const void *qual,UInt32 *n,void *out){
 id ref=nil; UInt32 value=0;
 if (scenario >= 20 && scenario != 21 && scenario != 33 && departed && object == added &&
     key->mSelector == kAudioObjectPropertyClass) return kAudioHardwareBadObjectError;
 switch(key->mSelector){
 case kAudioHardwarePropertyDefaultSystemOutputDevice: value=99; break;
 case kAudioHardwarePropertyDefaultOutputDevice: value=outputChanged?99:speaker; break;
 case kAudioObjectPropertyClass: value=object==speaker?kAudioDeviceClassID:object==agg?kAudioAggregateDeviceClassID:object==tap?kAudioTapClassID:kAudioProcessClassID;break;
 case kAudioDevicePropertyDeviceIsAlive: value=1;break;
 case kAudioDevicePropertyDeviceUID: ref=object==speaker?@"Speaker":aggregateUID;break;
 case kAudioDevicePropertyTransportType:value=kAudioDeviceTransportTypeBuiltIn;break;
 case kAudioDevicePropertyStreams:value=key->mScope==inputScope?81:82;break;
 case kAudioTapPropertyFormat:
 case kAudioStreamPropertyVirtualFormat: {
 Format f={48000,kAudioFormatLinearPCM,kAudioFormatFlagIsFloat|kAudioFormatFlagIsPacked,8,1,8,2,32,0}; memcpy(out,&f,sizeof f);return 0; }
 case kAudioTapPropertyUID: ref=tapUID;break;
 case kAudioAggregateDevicePropertyMainSubDevice:ref=@"Speaker";break;
 case kAudioAggregateDevicePropertyActiveSubDeviceList:value=speaker;break;
 case kAudioAggregateDevicePropertyFullSubDeviceList:ref=@[@"Speaker"];break;
 case kAudioAggregateDevicePropertyTapList:ref=@[tapUID];break;
 case kAudioAggregateDevicePropertyComposition:ref=@{@kAudioAggregateDeviceIsPrivateKey:@1};break;
 case kAudioProcessPropertyPID:
    value=1000000+object;
    if (scenario==23 && listReads==2 && object==added) value += 71;
    if (((scenario==24 && listReads==2) || scenario==32) && object==unrelated) value=1000000+added;
    if (scenario==25 && listReads==2 && object==prim) value+=91;
    break;
 case kAudioHardwarePropertyTranslatePIDToProcessObject:
    value=*(pid_t*)qual-1000000;
    if (scenario==32 && value==added) value=unrelated;
    break;
 case kAudioProcessPropertyIsRunningInput:
    value = scenario == 18 && object == prim; break;
 case kAudioProcessPropertyIsRunningOutput: value = 1; break;
 case kAudioProcessPropertyDevices:
    value = key->mScope == inputScope ? 71 : speaker; break;
 case kAudioProcessPropertyBundleID:
    if (scenario == 18 && object == prim) { ref = @"org.example.duplex"; break; }
    ref=object==prim?@"systemsoundserverd":(object==added||object==unrelated)?@"demo.music":@"com.apple.FaceTime";break;
 case kAudioHardwarePropertyProcessObjectList:
    listReads++;
    if (scenario==29 && listReads==2) return kAudioHardwareNotReadyError;
    ((UInt32*)out)[0]=prim;
    if(!departed) ((UInt32*)out)[1]=added;
    if (scenario==23 || scenario==24)
        ((UInt32*)out)[1]=scenario==23 && listReads==2 ? added : unrelated;
    return 0;
 case kAudioTapPropertyDescription:
    if (scenario < 10 || scenario >= 20) atomic_fetch_add(&frames,128);
    if (scenario==30 && listReads==2) current.stream=@1;
    if(waiting && ++afterSet==2){
      if(scenario!=2)callback(tap,1,&descriptionKey,ticketData);
      current=waiting;waiting=nil;
      if(scenario==3) current.processes=@[@(prim),@(wrong)];
      if(scenario==4) current.exclusive=true;
      if(scenario==5) current.stream=@1;
      if(scenario==6) outputChanged=true;
    }
    ref=current;break;
 default:abort();
 }
 if(ref) { *(CFTypeRef*)out=CFBridgingRetain(ref);return 0; }
 *(UInt32*)out=value;return 0;
}
static void fakeStart(int mode){
 scenario=mode;afterSet=listReads=setCalls=unregisterCalls=destroyCalls=releaseCalls=0;
 departed=false;outputChanged=false;waiting=nil;
 session.output=speaker;session.aggregate=agg;session.tap=tap;session.guardAttempted=true;session.held=true;
 session.duck=fakeDuck;session.running=true;session.sampleRate=48000;session.lastProgress=monotonicNS();session.shape=0x11;
 tapUID=NSUUID.UUID.UUIDString;aggregateUID=@"Private";outputUID=@"Speaker";sourceIdentities=@{@(prim):identity(prim)};
 current=speakerTap(sourceIdentities,false,[[NSUUID alloc]initWithUUIDString:tapUID]);
 assert(current&&SMIsHealthy());
}
int main(void){@autoreleasepool{
 uint32_t start[]={prim},both[]={added,prim},unsafe[]={prim,wrong};
 for(int mode=0;mode<9;mode++){
  fakeStart(mode);
  assert(SMUpdateSources(speaker,start,1)==0 && !setCalls);
  int v=SMUpdateSources(speaker,both,2);
  if(mode==1)assert(v==SM_SOURCE_UPDATE_FAILED);
  else if(mode==2) assert(v==SM_SOURCE_UPDATE_TIMEOUT);
  else if(mode>=3 && mode<=5) assert(v==SM_INVALID_TAP);
  else if(mode==6) assert(v==SM_ROUTE_CHANGED);
  else {
    assert(v==0&&SMIsHealthy()&&SMGuardHeld());
    if(mode==0){
     departed=true; current.processes=@[@(prim)];
     assert(SMUpdateSources(speaker,start,1)==0 && listReads==2 && SMGuardHeld() && SMIsHealthy());
     assert(SMUpdateSources(speaker,unsafe,2)==SM_UNSAFE_PROCESS);
    } else if(mode==7) {assert(SMUpdateSources(speaker,start,1)==SM_UNSAFE_PROCESS);}
    else {departed=true;assert(SMUpdateSources(speaker,start,1)==SM_INVALID_TAP);}
  }
  assert(!SMGuardHeld()&&!session.running&& !callback && unregisterCalls==1 && destroyCalls==2 && releaseCalls==1);
  assert(setCalls==1); SMStop(); assert(releaseCalls==1 && destroyCalls==2);
 }
 puts("9 isolated simulated HAL lifecycle scenarios passed, including late reads and release");
 for (int mode = 10; mode <= 18; ++mode) {
    scenario=mode;
    current=nil; waiting=nil; outputChanged=false; departed=false;
    releaseCalls=destroyCalls=holdCalls=liveStarts=warmStarts=inspectedFrames=0;
    gateOpen=true;
    if (mode == 18) {
        assert(numberIs(prim, kAudioProcessPropertyIsRunningInput, 1));
        assert(onlyID(prim, kAudioProcessPropertyDevices, inputScope) == 71);
        assert(onlyID(prim, kAudioProcessPropertyDevices, outputScope) == speaker);
        assert(SMEligibleSource(speaker, prim));
    }
    const int result = SMStart(speaker,start,1,100,trialGate);
    if (mode == 10 || mode == 18) {
        assert(result==0 && SMGuardHeld() && SMSignalSeen() && inspectedFrames);
        sendSyntheticFrames(false);
        assert(SMIsHealthy() && SMGuardHeld() && SMSignalSeen());
        SMStop();
    } else {
        int expected = mode == 15 ? SM_LIVE_UNVERIFIED : mode == 16 ? SM_NO_PROGRESS : SM_SESSION_ENDED;
        assert(result == expected && SMStatus() == expected && !inspectedFrames);
    }
    assert(!SMGuardHeld() && !session.running && !session.tap && !session.aggregate);
    assert(holdCalls == releaseCalls);
    if (mode == 11) assert(!warmStarts && !liveStarts && !holdCalls);
    if (mode == 12 || mode == 17) assert(warmStarts == 1 && !liveStarts && !holdCalls);
    if (mode == 13) assert(holdCalls == 1 && !liveStarts);
    if (mode == 14 || mode == 15 || mode == 16) assert(holdCalls == 1 && liveStarts == 1);
 }
 puts("9 simulated startup scenarios passed, including duplex playback, expired authorization and silent live tap");
 for (int mode=20;mode<=34;++mode) {
    fakeStart(0);
    assert(SMUpdateSources(speaker,both,2)==SM_OK && SMGuardHeld());
    assert(sourceIdentities.count==2 && current.processes.count==2 && !listReads);
    scenario=mode;
    departed=(mode!=22);
    if (mode!=28) current.processes=@[@(prim)];
    if (mode==26) current.processes=@[@(wrong)];
    if (mode==27) current.processes=@[];
    if (mode==34) current.deviceUID=@"different output";
    uint64_t previous=SMFrames();
    if (mode==33) {
        // Inside a requested update, even a seemingly valid subset is stale.
        assert(SMUpdateSources(speaker,both,2)==SM_INVALID_TAP && !listReads);
    } else if (mode==20 || mode==21 || mode==31 || mode==32) {
        // The old object vanished between the controller's poll and health.
        // Mode 21 simulates a late departure after the identity lookup.
        assert(SMIsHealthy() && SMFrames()>previous && SMGuardHeld());
        assert(SMHasPendingRetirements());
        assert(listReads==2 && sourceIdentities[@(prim)] && retiredBeforeUpdate[@(added)] && sourceIdentities.count==1);
        assert(!destroyCalls && !releaseCalls && setCalls==1 && !SMFaults());
        assert(SMIsHealthy() && listReads==2 && SMGuardHeld());
        if (mode==31) {
            departed=false;
            assert(SMUpdateSources(speaker,both,2)==SM_UNSAFE_PROCESS);
        } else if (mode==32) {
            uint32_t recycled[]={prim,unrelated};
            assert(SMUpdateSources(speaker,recycled,2)==SM_UNSAFE_PROCESS);
        } else {
            assert(SMUpdateSources(speaker,start,1)==SM_OK);
            assert(!SMHasPendingRetirements() && !retiredBeforeUpdate && SMGuardHeld() && setCalls==1);
            SMStop();
        }
    } else {
        assert(!SMIsHealthy());
        if (mode==22 || mode==23 || mode==24 || mode==25 || mode==28 || mode==29)
            assert(SMStatus()==SM_UNSAFE_PROCESS);
        else assert(SMStatus()==SM_INVALID_TAP);
    }
    assert(!SMHasPendingRetirements() && !SMGuardHeld() && !session.running && !retiredBeforeUpdate && !sourceIdentities);
    assert(destroyCalls==2 && releaseCalls==1 && setCalls==1 && !callback);
 }
 puts("15 heartbeat departure cases passed, with strict update checks and no implicit additions");
}}
