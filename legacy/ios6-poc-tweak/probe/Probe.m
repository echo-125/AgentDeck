//
//  AgentDeck Step-1 Probe —— 只读，不 hook，不改任何行为。
//
//  目的：在真机 iOS 6.1.3 的 SpringBoard 进程里，用 class_copyMethodList
//  枚举 SpringBoard / SBUIController / SBAssistantController 的真实方法表，
//  并扫描运行时所有含 Assistant / VoiceControl 的类。
//
//  输出：/var/mobile/agentdeck_step1_probe.log
//  开关：/var/mobile/agentdeck_step1_probe.off 存在时只装载、不写日志。
//
//  安全：不 MSHook，不调用任何私有方法，不修改对象；只在 constructor 里
//  延迟 2 秒读方法表并写文件。写失败静默忽略。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <fcntl.h>
#import <unistd.h>
#import <stdarg.h>
#import <string.h>
#import <stdlib.h>

#define PROBE_LOG  "/var/mobile/agentdeck_step1_probe.log"
#define PROBE_OFF  "/var/mobile/agentdeck_step1_probe.off"
#define PROBE_MAX  (2 * 1024 * 1024)

static int gFd = -1;
static size_t gWritten = 0;

static void PLog(const char *fmt, ...) {
    if (gFd < 0) return;
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf) - 2, fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    if (n > (int)sizeof(buf) - 2) n = (int)sizeof(buf) - 2;
    buf[n++] = '\n';
    if (gWritten + (size_t)n > PROBE_MAX) return;
    ssize_t ignored = write(gFd, buf, (size_t)n);
    (void)ignored;
    gWritten += (size_t)n;
}

static BOOL KeywordHit(const char *s) {
    if (s == NULL) return NO;
    const char *keys[] = {"menu", "home", "held", "hold", "siri",
                          "assistant", "voice", "lock", "button", "press"};
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        if (strcasestr(s, keys[i]) != NULL) return YES;
    }
    return NO;
}

static void DumpMethods(Class cls, const char *label, BOOL onlyKeywords) {
    if (cls == Nil) {
        PLog("CLASS %s = NIL", label);
        return;
    }
    PLog("");
    PLog("===== CLASS %s (%s) super=%s =====", label, class_getName(cls),
         class_getSuperclass(cls) ? class_getName(class_getSuperclass(cls)) : "(root)");

    for (int meta = 0; meta < 2; meta++) {
        Class target = meta ? object_getClass((id)cls) : cls;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(target, &count);
        PLog("--- %s methods: %u ---", meta ? "CLASS" : "INSTANCE", count);
        for (unsigned int i = 0; i < count; i++) {
            const char *name = sel_getName(method_getName(methods[i]));
            if (onlyKeywords && !KeywordHit(name)) continue;
            const char *types = method_getTypeEncoding(methods[i]);
            PLog("%s %s %s", meta ? "+" : "-", name, types ? types : "(no-types)");
        }
        if (methods) free(methods);
    }
}

static void ScanRuntimeClasses(void) {
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) {
        PLog("RUNTIME SCAN: objc_getClassList returned %d", count);
        return;
    }
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (classes == NULL) return;
    count = objc_getClassList(classes, count);
    PLog("");
    PLog("===== RUNTIME SCAN: %d classes, names containing Assistant/VoiceControl =====", count);
    for (int i = 0; i < count; i++) {
        const char *name = class_getName(classes[i]);
        if (name == NULL) continue;
        if (strcasestr(name, "Assistant") == NULL &&
            strcasestr(name, "VoiceControl") == NULL &&
            strcasestr(name, "VoiceServices") == NULL) continue;
        DumpMethods(classes[i], name, YES);
    }
    free(classes);
}

__attribute__((constructor)) static void Step1ProbeInit(void) {
    if (access(PROBE_OFF, F_OK) == 0) return;
    gFd = open(PROBE_LOG, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (gFd < 0) return;
    PLog("=== AgentDeck Step1 Probe loaded pid=%d ===", (int)getpid());

    // SpringBoard 的类在 constructor 时通常已注册；延迟 2 秒等它完成初始化。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        PLog("=== dump begin ===");
        DumpMethods(objc_getClass("SpringBoard"), "SpringBoard", NO);
        DumpMethods(objc_getClass("SBUIController"), "SBUIController", NO);
        DumpMethods(objc_getClass("SBAssistantController"), "SBAssistantController", NO);
        ScanRuntimeClasses();
        PLog("=== dump end ===");
    });
}
