#ifndef STEADY_AUDIO_BRIDGE_H
#define STEADY_AUDIO_BRIDGE_H
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The controller serializes all calls, including health polling and shutdown.
// This API never changes the system route. Pass Core Audio object IDs, not PIDs.
enum {
    SM_OK = 0,
    SM_BAD_ARGUMENT = -1,
    SM_UNSUPPORTED_OUTPUT = -2,
    SM_UNSAFE_PROCESS = -3,
    SM_GUARD_UNAVAILABLE = -4,
    SM_PERMISSION_ERROR = -5,
    SM_TAP_CREATE_ERROR = -6,
    SM_INVALID_TAP = -7,
    SM_AGGREGATE_CREATE_ERROR = -8,
    SM_INVALID_AGGREGATE = -9,
    SM_GUARD_ERROR = -10,
    SM_IO_REGISTER_ERROR = -11,
    SM_IO_START_ERROR = -12,
    SM_INVALID_BUFFERS = -13,
    SM_NO_PROGRESS = -14,
    SM_CLEANUP_ERROR = -15,
    SM_ROUTE_CHANGED = -16,
    SM_AWAITING_SIGNAL = -17
};

// Run off the main thread. The first start verifies a nonmuting tap before
// enabling passthrough. Silence is inconclusive and returns SM_AWAITING_SIGNAL.
// Replaces the previous session. A failure tears down the attempted session.
int32_t SMStart(uint32_t outputID, const uint32_t *processObjectIDs, uint32_t count);
void SMStop(void);
// Poll every 250 ms on the control queue. A failed health check stops the bridge.
bool SMIsHealthy(void);
// Counts from the current or most recent session, reset on the next start.
uint64_t SMFrames(void);
uint64_t SMFaults(void);
// Sticky until next start. Only real passthrough counts, never the warmup.
bool SMSignalSeen(void);
bool SMGuardHeld(void);
int32_t SMStatus(void);
// Symbol availability only. Does not request privacy access or start audio.
bool SMCanProtect(void);
// Read-only eligibility for one candidate. SMStart repeats the check.
bool SMEligibleSource(uint32_t output, uint32_t source);

#ifdef SM_OFFLINE_TESTS
int SMOfflineSelfTest(void);
#endif
#ifdef __cplusplus
}
#endif
#endif
