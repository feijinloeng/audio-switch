#pragma once

/// FFI buffer lengths and pointer arrays are caller-owned contracts: every
/// stereo PCM pointer passed with `frame_count` must reference at least
/// `2 * frame_count` Float32 samples, and every binding array passed with
/// `binding_count` must contain at least that many valid binding pointers.
/// The ABI cannot verify the allocation behind a raw pointer.

#include "CaptureFanout.h"
#include "ClockDomainBridge.h"
#include "DeviceRenderSession.h"
#include "RealtimeBusLimiter.h"
#include "RealtimeCallbackGate.h"
#include "RealtimeMixer.h"
#include "RealtimeRingBuffer.h"
#include "RouteBinding.h"
#include "AdaptiveASRC.h"
