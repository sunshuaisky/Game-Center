#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_OPTIONS(uint64_t, GCPS3PadButtons) {
    GCPS3PadButtonDPadUp    = (1ULL << 0),
    GCPS3PadButtonDPadDown  = (1ULL << 1),
    GCPS3PadButtonDPadLeft  = (1ULL << 2),
    GCPS3PadButtonDPadRight = (1ULL << 3),
    GCPS3PadButtonCross     = (1ULL << 4),
    GCPS3PadButtonCircle    = (1ULL << 5),
    GCPS3PadButtonSquare    = (1ULL << 6),
    GCPS3PadButtonTriangle  = (1ULL << 7),
    GCPS3PadButtonL1        = (1ULL << 8),
    GCPS3PadButtonR1        = (1ULL << 9),
    GCPS3PadButtonL2        = (1ULL << 10),
    GCPS3PadButtonR2        = (1ULL << 11),
    GCPS3PadButtonL3        = (1ULL << 12),
    GCPS3PadButtonR3        = (1ULL << 13),
    GCPS3PadButtonStart     = (1ULL << 14),
    GCPS3PadButtonSelect    = (1ULL << 15),
    GCPS3PadButtonPS        = (1ULL << 16),
};

typedef NS_ENUM(int32_t, GCPS3EmulationState) {
    GCPS3EmulationStateUnknown  = 0,
    GCPS3EmulationStateStopped  = 1,
    GCPS3EmulationStateLoading  = 2,
    GCPS3EmulationStateReady    = 3,
    GCPS3EmulationStateStarting = 4,
    GCPS3EmulationStateRunning  = 5,
    GCPS3EmulationStatePaused   = 6,
    GCPS3EmulationStateStopping = 7,
};

typedef void (^GCPS3InstallProgressBlock)(uint32_t completed, uint32_t total, NSString *stage);

NS_SWIFT_SENDABLE
@interface GCPS3InstalledGame : NSObject
@property (nonatomic, copy, readonly) NSString *titleID;
@property (nonatomic, copy, readonly) NSString *title;
@property (nonatomic, copy, readonly) NSString *version;
@property (nonatomic, copy, readonly) NSString *category;
@property (nonatomic, copy, readonly) NSString *path;
@property (nonatomic, assign, readonly) BOOL bootable;
@end

/// Thread-safe dynamic Objective-C bridge for RPCS3Core.framework (XITRIX/rpcs3 ABI v30).
/// Automatically probes iOS 26 Universal JIT / debugger status before loading RPCS3Core
/// and falls back cleanly to RPCS3_IOS_JITLESS=1 interpreter mode when JIT is absent.
NS_SWIFT_SENDABLE
@interface GCPS3Core : NSObject

@property (nonatomic, assign, readonly) BOOL usingJIT;
@property (nonatomic, assign, readonly) BOOL csDebugged;

+ (BOOL)isFrameworkAvailable;
+ (nullable instancetype)sharedCoreWithSupportPath:(NSString *)supportPath
                                         cachePath:(NSString *)cachePath
                                        preferJIT:(BOOL)preferJIT
                                             error:(NSError * _Nullable * _Nullable)error;

- (NSString *)firmwareVersion;
- (BOOL)installFirmwareAtPath:(NSString *)pupPath
                     progress:(nullable GCPS3InstallProgressBlock)progress
                        error:(NSError * _Nullable * _Nullable)error;

- (BOOL)installRAPAtPath:(NSString *)rapPath
                   error:(NSError * _Nullable * _Nullable)error;
- (BOOL)installISOAtPath:(NSString *)isoPath
                 keyPath:(nullable NSString *)keyPath
                progress:(nullable GCPS3InstallProgressBlock)progress
                   error:(NSError * _Nullable * _Nullable)error;
- (BOOL)installPackageAtPath:(NSString *)pkgPath
           expectedTitleID:(nullable NSString *)expectedTitleID
                    progress:(nullable GCPS3InstallProgressBlock)progress
                       error:(NSError * _Nullable * _Nullable)error;
- (BOOL)installZipAtPath:(NSString *)zipPath
                progress:(nullable GCPS3InstallProgressBlock)progress
                   error:(NSError * _Nullable * _Nullable)error;
- (BOOL)installFolderAtPath:(NSString *)folderPath
                   progress:(nullable GCPS3InstallProgressBlock)progress
                      error:(NSError * _Nullable * _Nullable)error;

- (NSArray<GCPS3InstalledGame *> *)installedGames;

- (BOOL)setDisplaySurfaceWithLayer:(nullable CAMetalLayer *)layer
                             width:(uint32_t)width
                            height:(uint32_t)height
                       refreshRate:(float)refreshRate
                             error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(setDisplaySurface(layer:width:height:refreshRate:));

- (void)setPadStateForPlayer:(uint32_t)playerIndex
                   connected:(BOOL)connected
                     buttons:(uint64_t)buttons
                  leftStickX:(float)leftStickX
                  leftStickY:(float)leftStickY
                 rightStickX:(float)rightStickX
                 rightStickY:(float)rightStickY
                 leftTrigger:(float)leftTrigger
                rightTrigger:(float)rightTrigger;

- (void)setGlobalSetting:(NSString *)key value:(NSString *)value;
- (void)setGameSettingForTitleID:(NSString *)titleID key:(NSString *)key value:(NSString *)value;
- (BOOL)clearShaderCacheForTitleID:(NSString *)titleID;

- (BOOL)bootGameWithTitleID:(NSString *)titleID
                      error:(NSError * _Nullable * _Nullable)error;
- (GCPS3EmulationState)emulationState;
- (NSString *)bootProgressStageWithPercent:(nullable double *)outPercent;
- (double)currentFPS;

- (void)pauseEmulation;
- (void)resumeEmulation;
- (void)stopEmulation;
- (NSString *)lastErrorMessage;

@end

NS_ASSUME_NONNULL_END
