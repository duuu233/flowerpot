#import "GeneratedPluginRegistrant.h"

// DeviceKit 的 Home 分类按 ID 取得 SDK 当前模型。缓存没有该设备时允许返回 nil。
#if __has_include(<ThingSmartDeviceKit/ThingSmartDeviceModel+Home.h>)
#import <ThingSmartDeviceKit/ThingSmartDeviceModel+Home.h>
static inline id _Nullable FlowerpotCurrentDeviceModel(NSString * _Nonnull deviceID) {
    return [ThingSmartDeviceModel deviceModelWithDeviceID:deviceID];
}
#else
static inline id _Nullable FlowerpotCurrentDeviceModel(NSString * _Nonnull deviceID) {
    return nil;
}
#endif
