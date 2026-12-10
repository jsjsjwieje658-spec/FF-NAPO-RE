#pragma once
#import <Foundation/Foundation.h>
#include <math.h>

// ============================================================
// AIMBOT — góc xoay, smoothing, FOV check
// Dựa trên aim @0x100024280 từ NAPO-ESP-FF binary
// ============================================================

typedef struct {
    float x, y, z;
} FFAimVec3;

typedef struct {
    float x, y, z, w;
} FFAimVec4;

typedef struct {
    float m[16];
} FFAimMatrix;

@interface FFAim : NSObject

+ (instancetype)shared;

// Tính góc quay từ source đến target (degrees)
+ (float)calcYaw:(FFAimVec3)src to:(FFAimVec3)dst;
+ (float)calcPitch:(FFAimVec3)src to:(FFAimVec3)dst;

// Smooth aim: trả về góc đã smooth
+ (float)smoothAngle:(float)current target:(float)target factor:(float)factor;

// FOV check: target có trong FOV không
+ (BOOL)inFov:(FFAimVec3)src target:(FFAimVec3)dst fovDegrees:(float)fov;

// World → Screen (dùng view-projection matrix)
+ (BOOL)worldToScreen:(FFAimVec3)world
               matrix:(FFAimMatrix *)matrix
                screenW:(float)sw
                screenH:(float)sh
                  outX:(float *)outX
                  outY:(float *)outY
                  outZ:(float *)outZ;

// Get aim angle từ local player đến target bone
+ (void)aimAtBone:(uint64_t)boneAddr
      localPlayer:(uint64_t)localAddr
          matrix:(FFAimMatrix *)matrix
          screenW:(float)sw
          screenH:(float)sh
        outYaw:(float *)outYaw
       outPitch:(float *)outPitch;

@end
