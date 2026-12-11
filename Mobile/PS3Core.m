#import "PS3Core.h"

#import <TargetConditionals.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <signal.h>
#import <stdlib.h>
#import <string.h>
#import <sys/mman.h>
#import <sys/ucontext.h>
#import <unistd.h>

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

#define GC_RPCS3_ABI_VERSION 30u
#define GC_CS_OPS_STATUS 0u
#define GC_CS_DEBUGGED 0x10000000u
#define GC_UNIVERSAL_JIT_BRK_INSN 0xd43e01a0u /* brk #0xf00d */
#define GC_UNIVERSAL_CMD_PREPARE 1ULL

typedef void (*gc_rpcs3_log_cb)(void *ctx, int32_t level, const char *msg);
typedef void (*gc_rpcs3_main_task)(void *task_ctx);
typedef void (*gc_rpcs3_main_cb)(void *ctx, gc_rpcs3_main_task task, void *task_ctx);
typedef void (*gc_rpcs3_progress_cb)(void *ctx, uint32_t completed, uint32_t total, const char *stage);

typedef struct {
    uint32_t abi_version;
    uint32_t struct_size;
    const char *application_support_path;
    const char *cache_path;
    gc_rpcs3_log_cb log_callback;
    gc_rpcs3_main_cb main_thread_callback;
    void *user_context;
    uint32_t expanded_jit_arena;
    uint32_t reserved;
} gc_rpcs3_config;

typedef struct {
    uint32_t struct_size;
    uint32_t width;
    uint32_t height;
    float refresh_rate;
    void *metal_layer;
} gc_rpcs3_display_surface;

typedef struct {
    uint32_t struct_size;
    uint32_t connected;
    uint64_t buttons;
    float left_stick_x;
    float left_stick_y;
    float right_stick_x;
    float right_stick_y;
    float left_trigger;
    float right_trigger;
} gc_rpcs3_pad_state;

typedef struct {
    uint32_t struct_size;
    const char *title_id;
    const char *title;
    const char *version;
    const char *category;
    const char *icon_path;
    const char *firmware_version;
    const char *path;
    uint32_t attribute;
    uint32_t bootable;
    uint32_t parental_level;
    uint32_t sound_format;
    uint32_t resolution;
    uint32_t reserved;
    uint64_t size_on_disk;
} gc_rpcs3_game_info;

typedef struct {
    uint32_t struct_size;
    uint32_t valid_fields;
    double frames_per_second;
    double cpu_usage_percent;
    double gpu_usage_percent;
    uint64_t memory_used_bytes;
    uint64_t memory_total_bytes;
} gc_rpcs3_perf_metrics;

typedef void (*gc_rpcs3_game_cb)(void *ctx, const gc_rpcs3_game_info *game);

typedef uint32_t (*fn_abi_version)(void);
typedef int32_t (*fn_initialize)(const gc_rpcs3_config *cfg);
typedef const char *(*fn_cstr_void)(void);
typedef int32_t (*fn_install_progress)(const char *path, gc_rpcs3_progress_cb cb, void *ctx);
typedef int32_t (*fn_install_iso)(const char *iso_path, const char *key_path, gc_rpcs3_progress_cb cb, void *ctx);
typedef int32_t (*fn_install_patch)(const char *title_id, const char *pkg_path, gc_rpcs3_progress_cb cb, void *ctx);
typedef int32_t (*fn_install_rap)(const char *rap_path);
typedef int32_t (*fn_enumerate_games)(gc_rpcs3_game_cb cb, void *ctx);
typedef int32_t (*fn_set_surface)(const gc_rpcs3_display_surface *surface);
typedef int32_t (*fn_set_pad)(uint32_t player, const gc_rpcs3_pad_state *state);
typedef int32_t (*fn_set_setting)(const char *key, const char *value);
typedef int32_t (*fn_set_game_setting)(const char *title_id, const char *key, const char *value);
typedef int32_t (*fn_clear_cache)(const char *title_id, int32_t cache_type, uint64_t *removed);
typedef int32_t (*fn_boot_game)(const char *title_id, const char *savestate_id);
typedef int32_t (*fn_void_status)(void);
typedef int32_t (*fn_boot_progress)(uint32_t *completed, uint32_t *total, char *stage, size_t cap);
typedef int32_t (*fn_perf_metrics)(gc_rpcs3_perf_metrics *metrics);

@implementation GCPS3InstalledGame
- (instancetype)initWithTitleID:(NSString *)titleID
                          title:(NSString *)title
                        version:(NSString *)version
                       category:(NSString *)category
                           path:(NSString *)path
                       bootable:(BOOL)bootable {
    self = [super init];
    if (self) {
        _titleID = [titleID copy];
        _title = [title copy];
        _version = [version copy];
        _category = [category copy];
        _path = [path copy];
        _bootable = bootable;
    }
    return self;
}
@end

#if defined(__aarch64__) && !TARGET_OS_SIMULATOR
static struct sigaction g_prev_sigtrap;

static void gc_ps3_sigtrap_fallback(int sig, siginfo_t *info, void *raw_ctx) {
    ucontext_t *ctx = (ucontext_t *)raw_ctx;
    if (!ctx || !ctx->uc_mcontext) {
        if ((g_prev_sigtrap.sa_flags & SA_SIGINFO) && g_prev_sigtrap.sa_sigaction) {
            g_prev_sigtrap.sa_sigaction(sig, info, raw_ctx);
        }
        return;
    }
    uintptr_t pc = (uintptr_t)__darwin_arm_thread_state64_get_pc(ctx->uc_mcontext->__ss);
    uint32_t insn = pc ? *(const uint32_t *)pc : 0;
    uint64_t cmd = ctx->uc_mcontext->__ss.__x[16];
    if (insn == GC_UNIVERSAL_JIT_BRK_INSN && cmd == GC_UNIVERSAL_CMD_PREPARE) {
        ctx->uc_mcontext->__ss.__x[0] = 0;
        __darwin_arm_thread_state64_set_pc_fptr(ctx->uc_mcontext->__ss, (void *)(pc + 4));
        return;
    }
    if ((g_prev_sigtrap.sa_flags & SA_SIGINFO) && g_prev_sigtrap.sa_sigaction) {
        g_prev_sigtrap.sa_sigaction(sig, info, raw_ctx);
    }
}

__attribute__((naked, noinline, optnone))
static uint64_t gc_ps3_universal_jit_call(uint64_t cmd, const void *addr, size_t len) {
    __asm__ volatile(
        "mov x16, x0\n"
        "mov x0, x1\n"
        "mov x1, x2\n"
        "brk #0xf00d\n"
        "ret\n"
    );
}

static BOOL gc_ps3_probe_universal_jit_once(void) {
    static NSLock *probeLock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        probeLock = [[NSLock alloc] init];
    });
    [probeLock lock];
    size_t len = (size_t)getpagesize();
    int tag = VM_MAKE_TAG(VM_MEMORY_APPLICATION_SPECIFIC_1);
    void *page = mmap(NULL, len, PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANON, tag, 0);
    if (page == MAP_FAILED) {
        [probeLock unlock];
        return NO;
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sigemptyset(&sa.sa_mask);
    sa.sa_sigaction = gc_ps3_sigtrap_fallback;
    sa.sa_flags = SA_SIGINFO;
    uint64_t res = 0;
    if (sigaction(SIGTRAP, &sa, &g_prev_sigtrap) == 0) {
        res = gc_ps3_universal_jit_call(GC_UNIVERSAL_CMD_PREPARE, page, len);
        sigaction(SIGTRAP, &g_prev_sigtrap, NULL);
    }
    munmap(page, len);
    [probeLock unlock];
    return res == (uint64_t)(uintptr_t)page;
}
#endif

static BOOL gc_ps3_is_cs_debugged(void) {
#if TARGET_OS_SIMULATOR
    return YES;
#else
    uint32_t flags = 0;
    if (csops(getpid(), GC_CS_OPS_STATUS, &flags, sizeof(flags)) != 0) {
        return NO;
    }
    return (flags & GC_CS_DEBUGGED) != 0;
#endif
}

static BOOL gc_ps3_prepare_jit_environment(BOOL preferJIT, BOOL *outDebugged) {
    BOOL debugged = gc_ps3_is_cs_debugged();
    if (outDebugged) *outDebugged = debugged;
#if TARGET_OS_SIMULATOR
    if (preferJIT) {
        unsetenv("RPCS3_IOS_JITLESS");
        return YES;
    }
    setenv("RPCS3_IOS_JITLESS", "1", 1);
    return NO;
#else
    if (!preferJIT || !debugged) {
        setenv("RPCS3_IOS_JITLESS", "1", 1);
        return NO;
    }
    NSOperatingSystemVersion ver = [[NSProcessInfo processInfo] operatingSystemVersion];
    if (ver.majorVersion < 26) {
        unsetenv("RPCS3_IOS_JITLESS");
        return YES;
    }
#if defined(__aarch64__)
    for (int attempt = 0; attempt < 5; attempt++) {
        if (gc_ps3_probe_universal_jit_once()) {
            unsetenv("RPCS3_IOS_JITLESS");
            return YES;
        }
        if (attempt < 4) {
            usleep(400 * 1000);
        }
    }
#endif
    setenv("RPCS3_IOS_JITLESS", "1", 1);
    return NO;
#endif
}

static void gc_ps3_main_thread_cb(void *ctx, gc_rpcs3_main_task task, void *task_ctx) {
    (void)ctx;
    if (!task) return;
    if ([NSThread isMainThread]) {
        task(task_ctx);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            task(task_ctx);
        });
    }
}

static void gc_ps3_log_cb(void *ctx, int32_t level, const char *msg) {
    (void)ctx;
    if (level <= 1 && msg && msg[0]) {
        NSLog(@"[RPCS3Core] %s", msg);
    }
}

static void gc_ps3_progress_trampoline(void *ctx, uint32_t completed, uint32_t total, const char *stage) {
    if (!ctx) return;
    GCPS3InstallProgressBlock block = (__bridge GCPS3InstallProgressBlock)ctx;
    NSString *text = stage ? [NSString stringWithUTF8String:stage] : @"";
    block(completed, total, text ?: @"");
}

static void gc_ps3_game_enum_trampoline(void *ctx, const gc_rpcs3_game_info *info) {
    if (!ctx || !info || !info->title_id) return;
    NSMutableArray<GCPS3InstalledGame *> *list = (__bridge NSMutableArray<GCPS3InstalledGame *> *)ctx;
    NSString *tid = [NSString stringWithUTF8String:info->title_id] ?: @"";
    if (tid.length == 0) return;
    NSString *title = info->title ? ([NSString stringWithUTF8String:info->title] ?: tid) : tid;
    NSString *ver = info->version ? ([NSString stringWithUTF8String:info->version] ?: @"") : @"";
    NSString *cat = info->category ? ([NSString stringWithUTF8String:info->category] ?: @"") : @"";
    NSString *path = info->path ? ([NSString stringWithUTF8String:info->path] ?: @"") : @"";
    GCPS3InstalledGame *game = [[GCPS3InstalledGame alloc] initWithTitleID:tid
                                                                     title:title
                                                                   version:ver
                                                                  category:cat
                                                                      path:path
                                                                  bootable:(info->bootable != 0)];
    [list addObject:game];
}

static float gc_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return 0.0f;
    return v < lo ? lo : (v > hi ? hi : v);
}

@implementation GCPS3Core {
    void *_handle;
    fn_abi_version _abiVersion;
    fn_initialize _initialize;
    fn_cstr_void _firmwareVersion;
    fn_install_progress _installFirmware;
    fn_install_rap _installRAP;
    fn_install_iso _installISO;
    fn_install_progress _installPackage;
    fn_install_patch _installPatch;
    fn_install_progress _installZip;
    fn_install_progress _installFolder;
    fn_enumerate_games _enumerateGames;
    fn_set_surface _setSurface;
    fn_set_pad _setPad;
    fn_set_setting _setSetting;
    fn_set_game_setting _setGameSetting;
    fn_clear_cache _clearCache;
    fn_boot_game _bootGame;
    fn_void_status _emulationState;
    fn_boot_progress _bootProgress;
    fn_perf_metrics _perfMetrics;
    fn_void_status _pauseEmulation;
    fn_void_status _resumeEmulation;
    fn_void_status _stopEmulation;
    fn_cstr_void _lastError;
}

+ (NSString *)frameworkBinaryPath {
    return [[NSBundle mainBundle].bundleURL URLByAppendingPathComponent:@"Frameworks/RPCS3Core.framework/RPCS3Core"].path;
}

+ (BOOL)isFrameworkAvailable {
    return [[NSFileManager defaultManager] fileExistsAtPath:[self frameworkBinaryPath]];
}

+ (NSError *)errorWithMessage:(NSString *)message code:(NSInteger)code {
    return [NSError errorWithDomain:@"com.phoenixicarus.gamecenter.ps3"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"PS3 核心操作失败"}];
}

+ (nullable instancetype)sharedCoreWithSupportPath:(NSString *)supportPath
                                         cachePath:(NSString *)cachePath
                                        preferJIT:(BOOL)preferJIT
                                             error:(NSError * _Nullable * _Nullable)error {
    static GCPS3Core *shared = nil;
    static NSLock *initLock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        initLock = [[NSLock alloc] init];
    });

    [initLock lock];
    if (shared != nil) {
        [initLock unlock];
        return shared;
    }

    GCPS3Core *candidate = [[GCPS3Core alloc] initInternalWithSupportPath:supportPath
                                                                cachePath:cachePath
                                                                preferJIT:preferJIT
                                                                    error:error];
    if (candidate != nil) {
        shared = candidate;
    }
    [initLock unlock];
    return candidate;
}

- (nullable instancetype)initInternalWithSupportPath:(NSString *)supportPath
                                           cachePath:(NSString *)cachePath
                                           preferJIT:(BOOL)preferJIT
                                               error:(NSError * _Nullable * _Nullable)error {
    self = [super init];
    if (!self) return nil;

    NSString *binaryPath = [GCPS3Core frameworkBinaryPath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:binaryPath]) {
        if (error) {
            *error = [GCPS3Core errorWithMessage:@"未找到内置的 RPCS3Core.framework。请在 Mac 端重新生成并安装最新版 iOS IPA。" code:1001];
        }
        return nil;
    }

    BOOL debugged = NO;
    BOOL jitReady = gc_ps3_prepare_jit_environment(preferJIT, &debugged);
    _usingJIT = jitReady;
    _csDebugged = debugged;

    /* RPCS3Core configures its embedded MoltenVK directly via VK_EXT_layer_settings;
     * avoid process-wide MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS / PREFILL overrides. */
    setenv("MVK_CONFIG_FAST_MATH_ENABLED", "1", 0);
    setenv("MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION", "1", 0);

    _handle = dlopen(binaryPath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!_handle) {
        const char *dlErr = dlerror();
        NSString *detail = dlErr ? [NSString stringWithUTF8String:dlErr] : @"";
        if (error) {
            *error = [GCPS3Core errorWithMessage:[NSString stringWithFormat:@"无法加载 PS3 引擎（RPCS3Core.framework）。%@",
                                                  detail.length ? [@"\n" stringByAppendingString:detail] : @""]
                                            code:1002];
        }
        return nil;
    }

#define LOAD_SYM(field, sym_name, type) do { \
    void *p = dlsym(_handle, sym_name); \
    if (!p) { \
        if (error) *error = [GCPS3Core errorWithMessage:[@"PS3 核心缺少符号：" stringByAppendingString:@sym_name] code:1003]; \
        dlclose(_handle); \
        _handle = NULL; \
        return nil; \
    } \
    field = (type)p; \
} while (0)

    LOAD_SYM(_abiVersion, "rpcs3_ios_abi_version", fn_abi_version);
    LOAD_SYM(_initialize, "rpcs3_ios_initialize", fn_initialize);
    LOAD_SYM(_firmwareVersion, "rpcs3_ios_firmware_version", fn_cstr_void);
    LOAD_SYM(_installFirmware, "rpcs3_ios_install_firmware", fn_install_progress);
    LOAD_SYM(_installRAP, "rpcs3_ios_install_rap", fn_install_rap);
    LOAD_SYM(_installISO, "rpcs3_ios_install_iso", fn_install_iso);
    LOAD_SYM(_installPackage, "rpcs3_ios_install_package", fn_install_progress);
    LOAD_SYM(_installPatch, "rpcs3_ios_install_game_patch", fn_install_patch);
    LOAD_SYM(_installZip, "rpcs3_ios_install_zip", fn_install_progress);
    LOAD_SYM(_installFolder, "rpcs3_ios_install_folder", fn_install_progress);
    LOAD_SYM(_enumerateGames, "rpcs3_ios_enumerate_games", fn_enumerate_games);
    LOAD_SYM(_setSurface, "rpcs3_ios_set_display_surface", fn_set_surface);
    LOAD_SYM(_setPad, "rpcs3_ios_set_pad_state", fn_set_pad);
    LOAD_SYM(_setSetting, "rpcs3_ios_set_setting", fn_set_setting);
    LOAD_SYM(_setGameSetting, "rpcs3_ios_set_game_setting", fn_set_game_setting);
    LOAD_SYM(_clearCache, "rpcs3_ios_clear_game_cache", fn_clear_cache);
    LOAD_SYM(_bootGame, "rpcs3_ios_boot_game", fn_boot_game);
    LOAD_SYM(_emulationState, "rpcs3_ios_get_emulation_state", fn_void_status);
    LOAD_SYM(_bootProgress, "rpcs3_ios_get_boot_progress", fn_boot_progress);
    LOAD_SYM(_perfMetrics, "rpcs3_ios_get_performance_metrics", fn_perf_metrics);
    LOAD_SYM(_pauseEmulation, "rpcs3_ios_pause_emulation", fn_void_status);
    LOAD_SYM(_resumeEmulation, "rpcs3_ios_resume_emulation", fn_void_status);
    LOAD_SYM(_stopEmulation, "rpcs3_ios_stop_emulation", fn_void_status);
    LOAD_SYM(_lastError, "rpcs3_ios_last_error", fn_cstr_void);
#undef LOAD_SYM

    uint32_t abi = _abiVersion();
    if (abi != GC_RPCS3_ABI_VERSION) {
        if (error) {
            *error = [GCPS3Core errorWithMessage:[NSString stringWithFormat:@"RPCS3Core ABI 版本不匹配（当前 %u，期望 %u）。", abi, GC_RPCS3_ABI_VERSION]
                                            code:1004];
        }
        return nil;
    }

    /* Keep the standard 256 MiB JIT arena (expanded_jit_arena = 0, matching RPCS3.app default)
     * so RPCS3's 4 GiB guest VM + RSX textures stay safely under iOS Jetsam limits. */
    gc_rpcs3_config cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.abi_version = abi;
    cfg.struct_size = sizeof(cfg);
    cfg.application_support_path = supportPath.fileSystemRepresentation;
    cfg.cache_path = cachePath.fileSystemRepresentation;
    cfg.log_callback = gc_ps3_log_cb;
    cfg.main_thread_callback = gc_ps3_main_thread_cb;
    cfg.user_context = NULL;
    cfg.expanded_jit_arena = 0;
    cfg.reserved = 0;

    int32_t rc = _initialize(&cfg);
    if (rc != 0) {
        NSString *detail = [self lastErrorMessage];
        if (error) {
            *error = [GCPS3Core errorWithMessage:[NSString stringWithFormat:@"初始化 PS3 运行环境失败（状态码 %d）%@",
                                                  rc, detail.length ? [@"：" stringByAppendingString:detail] : @"。"]
                                            code:rc];
        }
        return nil;
    }
    return self;
}

- (NSString *)lastErrorMessage {
    if (!_lastError) return @"";
    const char *raw = _lastError();
    if (!raw || !raw[0]) return @"";
    return [NSString stringWithUTF8String:raw] ?: @"";
}

- (NSString *)firmwareVersion {
    if (!_firmwareVersion) return @"";
    const char *raw = _firmwareVersion();
    if (!raw || !raw[0]) return @"";
    return [NSString stringWithUTF8String:raw] ?: @"";
}

- (BOOL)installFirmwareAtPath:(NSString *)pupPath
                     progress:(nullable GCPS3InstallProgressBlock)progress
                        error:(NSError * _Nullable * _Nullable)error {
    void *ctx = progress ? (__bridge void *)progress : NULL;
    int32_t rc = _installFirmware(pupPath.fileSystemRepresentation, progress ? gc_ps3_progress_trampoline : NULL, ctx);
    if (rc != 0) {
        if (error) {
            NSString *detail = [self lastErrorMessage];
            *error = [GCPS3Core errorWithMessage:(detail.length ? detail : @"安装 PS3 系统固件失败。") code:rc];
        }
        return NO;
    }
    return YES;
}

- (BOOL)installRAPAtPath:(NSString *)rapPath
                   error:(NSError * _Nullable * _Nullable)error {
    int32_t rc = _installRAP(rapPath.fileSystemRepresentation);
    if (rc != 0) {
        if (error) {
            NSString *detail = [self lastErrorMessage];
            *error = [GCPS3Core errorWithMessage:(detail.length ? detail : @"安装 RAP 授权文件失败。") code:rc];
        }
        return NO;
    }
    return YES;
}

- (BOOL)installISOAtPath:(NSString *)isoPath
                 keyPath:(nullable NSString *)keyPath
                progress:(nullable GCPS3InstallProgressBlock)progress
                   error:(NSError * _Nullable * _Nullable)error {
    void *ctx = progress ? (__bridge void *)progress : NULL;
    const char *cKey = keyPath.length ? keyPath.fileSystemRepresentation : NULL;
    int32_t rc = _installISO(isoPath.fileSystemRepresentation, cKey, progress ? gc_ps3_progress_trampoline : NULL, ctx);
    if (rc != 0) {
        if (error) {
            NSString *detail = [self lastErrorMessage];
            *error = [GCPS3Core errorWithMessage:(detail.length ? detail : @"安装 PS3 光盘镜像失败。") code:rc];
        }
        return NO;
    }
    return YES;
}

- (BOOL)installPackageAtPath:(NSString *)pkgPath
           expectedTitleID:(nullable NSString *)expectedTitleID
                    progress:(nullable GCPS3InstallProgressBlock)progress
                       error:(NSError * _Nullable * _Nullable)error {
    void *ctx = progress ? (__bridge void *)progress : NULL;
    int32_t rc = _installPackage(pkgPath.fileSystemRepresentation, progress ? gc_ps3_progress_trampoline : NULL, ctx);
    if (rc != 0 && expectedTitleID.length > 0 && _installPatch != NULL) {
        int32_t patchRC = _installPatch(expectedTitleID.UTF8String, pkgPath.fileSystemRepresentation,
                                        progress ? gc_ps3_progress_trampoline : NULL, ctx);
        if (patchRC == 0) return YES;
    }
    if (rc != 0) {
        if (error) {
            NSString *detail = [self lastErrorMessage];
            *error = [GCPS3Core errorWithMessage:(detail.length ? detail : @"安装 PS3 PKG 安装包失败。") code:rc];
        }
        return NO;
    }
    return YES;
}

- (BOOL)installZipAtPath:(NSString *)zipPath
                progress:(nullable GCPS3InstallProgressBlock)progress
                   error:(NSError * _Nullable * _Nullable)error {
    void *ctx = progress ? (__bridge void *)progress : NULL;
    int32_t rc = _installZip(zipPath.fileSystemRepresentation, progress ? gc_ps3_progress_trampoline : NULL, ctx);
    if (rc != 0) {
        if (error) {
            NSString *detail = [self lastErrorMessage];
            *error = [GCPS3Core errorWithMessage:(detail.length ? detail : @"解压安装 PS3 ZIP 压缩包失败。") code:rc];
        }
        return NO;
    }
    return YES;
}

- (BOOL)installFolderAtPath:(NSString *)folderPath
                   progress:(nullable GCPS3InstallProgressBlock)progress
                      error:(NSError * _Nullable * _Nullable)error {
    void *ctx = progress ? (__bridge void *)progress : NULL;
    int32_t rc = _installFolder(folderPath.fileSystemRepresentation, progress ? gc_ps3_progress_trampoline : NULL, ctx);
    if (rc != 0) {
        if (error) {
            NSString *detail = [self lastErrorMessage];
            *error = [GCPS3Core errorWithMessage:(detail.length ? detail : @"安装 PS3 游戏目录失败。") code:rc];
        }
        return NO;
    }
    return YES;
}

- (NSArray<GCPS3InstalledGame *> *)installedGames {
    NSMutableArray<GCPS3InstalledGame *> *list = [NSMutableArray array];
    _enumerateGames(gc_ps3_game_enum_trampoline, (__bridge void *)list);
    return [list copy];
}

- (BOOL)setDisplaySurfaceWithLayer:(nullable CAMetalLayer *)layer
                             width:(uint32_t)width
                            height:(uint32_t)height
                       refreshRate:(float)refreshRate
                             error:(NSError * _Nullable * _Nullable)error {
    if (!layer) {
        int32_t rc = _setSurface(NULL);
        if (rc != 0 && error) {
            *error = [GCPS3Core errorWithMessage:[self lastErrorMessage] code:rc];
        }
        return rc == 0;
    }
    gc_rpcs3_display_surface surface;
    memset(&surface, 0, sizeof(surface));
    surface.struct_size = sizeof(surface);
    surface.width = width > 0 ? width : 1280;
    surface.height = height > 0 ? height : 720;
    surface.refresh_rate = (isfinite(refreshRate) && refreshRate > 0.0f) ? refreshRate : 60.0f;
    surface.metal_layer = (__bridge void *)layer;
    int32_t rc = _setSurface(&surface);
    if (rc != 0) {
        if (error) {
            NSString *detail = [self lastErrorMessage];
            *error = [GCPS3Core errorWithMessage:(detail.length ? detail : @"无法绑定 PS3 Metal 渲染图层。") code:rc];
        }
        return NO;
    }
    return YES;
}

- (void)setPadStateForPlayer:(uint32_t)playerIndex
                   connected:(BOOL)connected
                     buttons:(uint64_t)buttons
                  leftStickX:(float)leftStickX
                  leftStickY:(float)leftStickY
                 rightStickX:(float)rightStickX
                 rightStickY:(float)rightStickY
                 leftTrigger:(float)leftTrigger
                rightTrigger:(float)rightTrigger {
    if (playerIndex >= 7 || !_setPad) return;
    gc_rpcs3_pad_state pad;
    memset(&pad, 0, sizeof(pad));
    pad.struct_size = sizeof(pad);
    pad.connected = connected ? 1u : 0u;
    pad.buttons = buttons & 0x1FFFFULL;
    pad.left_stick_x = gc_clampf(leftStickX, -1.0f, 1.0f);
    pad.left_stick_y = gc_clampf(leftStickY, -1.0f, 1.0f);
    pad.right_stick_x = gc_clampf(rightStickX, -1.0f, 1.0f);
    pad.right_stick_y = gc_clampf(rightStickY, -1.0f, 1.0f);
    pad.left_trigger = gc_clampf(leftTrigger, 0.0f, 1.0f);
    pad.right_trigger = gc_clampf(rightTrigger, 0.0f, 1.0f);
    _setPad(playerIndex, &pad);
}

- (void)setGlobalSetting:(NSString *)key value:(NSString *)value {
    if (!_setSetting || !key.length || !value) return;
    _setSetting(key.UTF8String, value.UTF8String);
}

- (void)setGameSettingForTitleID:(NSString *)titleID key:(NSString *)key value:(NSString *)value {
    if (!_setGameSetting || !titleID.length || !key.length || !value) return;
    _setGameSetting(titleID.UTF8String, key.UTF8String, value.UTF8String);
}

- (BOOL)clearShaderCacheForTitleID:(NSString *)titleID {
    if (!_clearCache || !titleID.length) return NO;
    uint64_t removed = 0;
    /* RPCS3_IOS_GAME_CACHE_SHADER = 1 */
    return _clearCache(titleID.UTF8String, 1, &removed) == 0;
}

- (BOOL)bootGameWithTitleID:(NSString *)titleID
                      error:(NSError * _Nullable * _Nullable)error {
    int32_t rc = _bootGame(titleID.UTF8String, NULL);
    if (rc != 0) {
        if (error) {
            NSString *detail = [self lastErrorMessage];
            *error = [GCPS3Core errorWithMessage:(detail.length ? detail : @"启动 PS3 游戏失败。") code:rc];
        }
        return NO;
    }
    return YES;
}

- (GCPS3EmulationState)emulationState {
    if (!_emulationState) return GCPS3EmulationStateUnknown;
    return (GCPS3EmulationState)_emulationState();
}

- (NSString *)bootProgressStageWithPercent:(nullable double *)outPercent {
    if (!_bootProgress) return @"";
    uint32_t completed = 0;
    uint32_t total = 0;
    char stage[512] = {0};
    if (_bootProgress(&completed, &total, stage, sizeof(stage)) != 0) {
        if (outPercent) *outPercent = -1.0;
        return @"";
    }
    if (outPercent) {
        *outPercent = total > 0 ? ((double)completed * 100.0 / (double)total) : -1.0;
    }
    return stage[0] ? ([NSString stringWithUTF8String:stage] ?: @"") : @"";
}

- (double)currentFPS {
    if (!_perfMetrics) return 0.0;
    gc_rpcs3_perf_metrics m;
    memset(&m, 0, sizeof(m));
    m.struct_size = sizeof(m);
    if (_perfMetrics(&m) != 0) return 0.0;
    if ((m.valid_fields & 1u) != 0 && isfinite(m.frames_per_second) && m.frames_per_second >= 0.0) {
        return m.frames_per_second;
    }
    return 0.0;
}

- (void)pauseEmulation {
    if (_pauseEmulation) _pauseEmulation();
}

- (void)resumeEmulation {
    if (_resumeEmulation) _resumeEmulation();
}

- (void)stopEmulation {
    if (_stopEmulation) _stopEmulation();
}

@end
