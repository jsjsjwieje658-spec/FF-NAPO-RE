#import "FFAim.h"
#include <math.h>

#define DEG2RAD(d) ((d) * 3.14159265358979f / 180.0f)
#define RAD2DEG(r) ((r) * 180.0f / 3.14159265358979f)

@implementation FFAim

+ (instancetype)shared {
    static FFAim *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

// ============================================================
// ANGLE CALCULATIONS (dựa trên aim @0x100024280)
// ============================================================

+ (float)calcYaw:(FFAimVec3)src to:(FFAimVec3)dst {
    float dx = dst.x - src.x;
    float dz = dst.z - src.z;
    return RAD2DEG(atan2f(dx, dz));
}

+ (float)calcPitch:(FFAimVec3)src to:(FFAimVec3)dst {
    float dx = dst.x - src.x;
    float dy = dst.y - src.y;
    float dz = dst.z - src.z;
    float dist = sqrtf(dx * dx + dz * dz);
    return RAD2DEG(atan2f(dy, dist));
}

// ============================================================
// SMOOTHING (exponential smoothing)
// ============================================================

+ (float)smoothAngle:(float)current target:(float)target factor:(float)factor {
    if (factor <= 1.0f) return target;
    
    float diff = target - current;
    // Normalize angle difference to [-180, 180]
    while (diff > 180.0f) diff -= 360.0f;
    while (diff < -180.0f) diff += 360.0f;
    
    return current + diff / factor;
}

// ============================================================
// FOV CHECK
// ============================================================

+ (BOOL)inFov:(FFAimVec3)src target:(FFAimVec3)dst fovDegrees:(float)fov {
    float yaw = [self calcYaw:src to:dst];
    float pitch = [self calcPitch:src to:dst];
    
    // Giả sử local player đang nhìn về yaw=0, pitch=0
    // (cần adjust theo camera rotation thực tế)
    float halfFov = fov / 2.0f;
    return (fabsf(yaw) <= halfFov && fabsf(pitch) <= halfFov);
}

// ============================================================
// WORLD → SCREEN (view-projection matrix)
// ============================================================

+ (BOOL)worldToScreen:(FFAimVec3)world
               matrix:(FFAimMatrix *)matrix
              screenW:(float)sw
              screenH:(float)sh
                 outX:(float *)outX
                 outY:(float *)outY
                 outZ:(float *)outZ {
    if (!matrix) return NO;
    
    float *m = matrix->m;
    
    // Clip space
    float cx = world.x * m[0] + world.y * m[4] + world.z * m[8]  + m[12];
    float cy = world.x * m[1] + world.y * m[5] + world.z * m[9]  + m[13];
    float cz = world.x * m[2] + world.y * m[6] + world.z * m[10] + m[14];
    float cw = world.x * m[3] + world.y * m[7] + world.z * m[11] + m[15];
    
    if (cw < 0.001f) return NO; // behind camera
    
    // NDC
    float nx = cx / cw;
    float ny = cy / cw;
    
    // Screen coords
    *outX = (nx + 1.0f) * 0.5f * sw;
    *outY = (1.0f - ny) * 0.5f * sh;
    *outZ = cw;
    
    return YES;
}

// ============================================================
// AIM AT BONE — kết hợp đọc vị trí + tính góc
// ============================================================

+ (void)aimAtBone:(uint64_t)boneAddr
      localPlayer:(uint64_t)localAddr
            matrix:(FFAimMatrix *)matrix
          screenW:(float)sw
          screenH:(float)sh
             outYaw:(float *)outYaw
           outPitch:(float *)outPitch {
    
    // Đọc vị trí bone (world position)
    FFAimVec3 bonePos = {0};
    // Giả sử boneAddr đã trỏ tới world position (x, y, z floats)
    // Cần đọc từ memory — caller responsibility
    
    // Đọc vị trí local player
    FFAimVec3 localPos = {0};
    // Tương tự
    
    // Tính góc
    if (outYaw) *outYaw = [self calcYaw:localPos to:bonePos];
    if (outPitch) *outPitch = [self calcPitch:localPos to:bonePos];
}

@end
