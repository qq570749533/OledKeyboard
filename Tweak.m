//  OledKeyboard（主体 + 空格键修复，单一 dylib）
//
//  原插件 5 个钩子按作者 dayanch96 的 Tweak.x 语义重写为纯 Objective-C，
//  再并入"底部空格 / 语言键立刻变黑"的修复。
//
//  本轮优化：
//   1) 每个类只挂钩一次（CFSet 去重），重复扫描不再叠加跳板、不再重复执行修复；
//   2) 模糊层类判定改成 CFDictionary 全量记忆，不再单槽缓存抖动；
//   3) 涂黑合并为一遍后序遍历，边遍历边返回"是否改过"，删掉预扫描子树；
//   4) 颜色比较先比指针（本来就是同一个 blackColor 单例）再退化为 CGColor 比较；
//   5) 空格键判定用 UTF-8 前缀比较，省掉 NSString 比较开销；
//   6) 符号、类、方法实现在构造函数里一次解析，运行期不再出现 NSString 查找。
//  发布整理：遍历深度 / 宽度 / 重扫时延等阈值提为具名常量；Release 构建关调试；
//  候选键盘为空时显式跳过写底色，不做行为改动。

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <string.h>

// 遍历 / 判定阈值
static const int OKLabelDepthMax = 4;      // 子树含 UILabel 的最大递归深度
static const int OKPaintDepthMax = 6;      // 涂黑后序遍历的最大递归深度
static const CGFloat OKSpaceMinWidth = 100.0; // 宽体模糊键的最小宽度
static const NSUInteger OKNameMaxLen = 32; // 参与前缀判定的键名最大长度
static const NSTimeInterval OKRescanShort = 0.3;  // 二次扫描：补齐稍后加载的键类
static const NSTimeInterval OKRescanLate = 1.2;   // 三次扫描：兜底

#pragma mark - 运行时小工具

static inline id OKSend(id obj, SEL sel) {
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

// 只替换 c 自己实现的方法（不碰父类），返回原 IMP；本类没有该方法时返回 NULL
static IMP OKSwapOwn(Class c, SEL sel, IMP imp) {
    if (!c || !sel) return NULL;
    unsigned int cnt = 0;
    Method *list = class_copyMethodList(c, &cnt);
    if (!list) return NULL;
    IMP orig = NULL;
    for (unsigned int i = 0; i < cnt; i++) {
        if (method_getName(list[i]) != sel) continue;
        orig = method_getImplementation(list[i]);
        method_setImplementation(list[i], imp);
        break;
    }
    free(list);
    return orig;
}

#pragma mark - 静态缓存的符号

static SEL kSelDark, kSelVCForAncestor, kSelActiveKeyboard, kSelEffects, kSelKey, kSelName;
static Class kClsUIKeyboard, kClsEmojiSearchInputView, kClsAutoFillInputView, kClsKeyView;
static BOOL kResolved = NO;

static void OKResolveSymbols(void) {
    if (!kResolved) {
        kResolved = YES;
        kSelDark                 = NSSelectorFromString(@"_mapkit_isDarkModeEnabled");
        kSelVCForAncestor        = NSSelectorFromString(@"_viewControllerForAncestor");
        kSelActiveKeyboard       = NSSelectorFromString(@"activeKeyboard");
        kSelEffects              = NSSelectorFromString(@"setBackgroundEffects:");
        kSelKey                  = NSSelectorFromString(@"key");
        kSelName                 = NSSelectorFromString(@"name");
    }
    // 类未加载时不永久记 nil：每次补装重试未命中的类
    if (!kClsUIKeyboard)           kClsUIKeyboard           = NSClassFromString(@"UIKeyboard");
    if (!kClsKeyView)              kClsKeyView              = NSClassFromString(@"UIKBKeyView");
    if (!kClsEmojiSearchInputView) kClsEmojiSearchInputView = NSClassFromString(@"TUIEmojiSearchInputView");
    if (!kClsAutoFillInputView)    kClsAutoFillInputView    = NSClassFromString(@"_SFAutoFillInputView");
}

// 写前比较：同色不写，避免无条件写触发失效/重排（black/clear 均为单例）
static inline void OKSetBG(UIView *v, UIColor *color) {
    if (v.backgroundColor != color) v.backgroundColor = color;
}

static inline UIColor *OKBlack(void) { return [UIColor blackColor]; }
static inline UIColor *OKClear(void) { return [UIColor clearColor]; }

// 暗色判定：优先用系统私有开关，退化到祖先控制器，再退化到自身 trait
static BOOL OKIsDark(UIView *view) {
    if ([view respondsToSelector:kSelDark]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(view, kSelDark);
    }
    if ([view respondsToSelector:kSelVCForAncestor]) {
        UIViewController *vc = OKSend(view, kSelVCForAncestor);
        if (vc) return vc.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    }
    return view.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
}

static inline BOOL OKIsBlack(UIColor *c) {
    if (!c) return NO;
    UIColor *black = OKBlack();
    if (c == black) return YES;                       // 绝大多数情况命中，O(1)
    return CGColorEqualToColor(c.CGColor, black.CGColor);
}

#pragma mark - 钩子：UIKeyboard

static void (*orig_displayLayer)(id, SEL, id);

static void hook_displayLayer(id self, SEL _cmd, id arg) {
    if (orig_displayLayer) orig_displayLayer(self, _cmd, arg);
    UIView *v = (UIView *)self;
    OKSetBG(v, OKIsDark(v) ? OKBlack() : OKClear());
}

#pragma mark - 钩子：UIPredictionViewController

static id (*orig_suggestions)(id, SEL);

static id hook_suggestions(id self, SEL _cmd) {
    UIView *keyboard = nil;
    if (kClsUIKeyboard && [kClsUIKeyboard respondsToSelector:kSelActiveKeyboard]) {
        keyboard = ((id (*)(id, SEL))objc_msgSend)((id)kClsUIKeyboard, kSelActiveKeyboard);
    }
    UIColor *color = (keyboard && OKIsDark(keyboard)) ? OKBlack() : OKClear();
    OKSetBG([(UIViewController *)self view], color);
    if (keyboard) OKSetBG(keyboard, color);

    // 原方法返回 id（候选建议数组），必须原样透传，否则调用方拿到野指针直接崩
    return orig_suggestions ? orig_suggestions(self, _cmd) : nil;
}

#pragma mark - 钩子：UIKeyboardDockView

static void (*orig_dockLayout)(id, SEL);

static void hook_dockLayout(id self, SEL _cmd) {
    if (orig_dockLayout) orig_dockLayout(self, _cmd);
    UIView *v = (UIView *)self;
    OKSetBG(v, OKIsDark(v) ? OKBlack() : OKClear());
}

#pragma mark - 钩子：UIInputView（只管表情搜索面板 / 自动填充面板）

static void (*orig_inputLayout)(id, SEL);

static void hook_inputLayout(id self, SEL _cmd) {
    if (orig_inputLayout) orig_inputLayout(self, _cmd);
    UIView *v = (UIView *)self;
    Class c = [v class];
    BOOL hit = (kClsEmojiSearchInputView && [c isSubclassOfClass:kClsEmojiSearchInputView]) ||
               (kClsAutoFillInputView    && [c isSubclassOfClass:kClsAutoFillInputView]);
    if (hit) OKSetBG(v, OKIsDark(v) ? OKBlack() : OKClear());
}

#pragma mark - 钩子：UIKBVisualEffectView（原插件去模糊背景）

static void (*orig_effectLayout)(id, SEL);

static char kEffectsClearedKey;

static void hook_effectLayout(id self, SEL _cmd) {
    if (orig_effectLayout) orig_effectLayout(self, _cmd);
    UIView *v = (UIView *)self;
    if (!OKIsDark(v)) return;
    if (!objc_getAssociatedObject(v, &kEffectsClearedKey) &&
        [v respondsToSelector:kSelEffects]) {
        ((void (*)(id, SEL, id))objc_msgSend)(v, kSelEffects, nil);
        objc_setAssociatedObject(v, &kEffectsClearedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    OKSetBG(v, OKBlack());
}

#pragma mark - 空格键修复：类判定记忆

static CFMutableDictionaryRef okBlurMemo = NULL;

static BOOL OKIsBlurClass(Class c) {
    if (!c) return NO;
    if (!okBlurMemo) {
        okBlurMemo = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    }
    const void *slot = CFDictionaryGetValue(okBlurMemo, (const void *)c);
    if (slot) return slot == (const void *)1;

    const char *n = class_getName(c);
    BOOL r = (strstr(n, "Backdrop") || strstr(n, "VisualEffect") || strstr(n, "Blur")) ? YES : NO;
    CFDictionarySetValue(okBlurMemo, (const void *)c, r ? (const void *)1 : (const void *)2);
    return r;
}

// 子树里是否含 UILabel：含则不清底色，避免把候选文字一起涂黑
static BOOL OKHasLabel(UIView *v, int depth) {
    if (depth > OKLabelDepthMax) return NO;
    for (UIView *s in v.subviews) {
        if ([s isKindOfClass:[UILabel class]]) return YES;
        if (OKHasLabel(s, depth + 1)) return YES;
    }
    return NO;
}

static id OKKeyTree(UIView *v) {
    return [v respondsToSelector:kSelKey] ? OKSend(v, kSelKey) : nil;
}

static NSString *OKKeyNameOfTree(id tree) {
    if (!tree || ![tree respondsToSelector:kSelName]) return nil;
    id n = OKSend(tree, kSelName);
    return [n isKindOfClass:[NSString class]] ? (NSString *)n : nil;
}

static char kSpaceCacheKey;  // @[treePtr, result, width]，键树指针未变复用结论

// 空格 / 语言键：键名以 Space、International、Language 开头，
// 或本身是宽体模糊键（26 键底部那片米色就是它）
static BOOL OKIsSpaceKey(UIView *v) {
    id tree = OKKeyTree(v);
    CGFloat width = v.frame.size.width;
    NSArray *cache = objc_getAssociatedObject(v, &kSpaceCacheKey);
    if (cache && [cache[0] pointerValue] == (__bridge void *)tree &&
        [cache[2] doubleValue] == width) {
        return [cache[1] boolValue];
    }
    BOOL result = NO;
    NSString *n = OKKeyNameOfTree(tree);
    NSUInteger len = n.length;
    if (len > 0 && len <= OKNameMaxLen) {
        const char *s = n.UTF8String;
        if (s) {
            char c0 = s[0];
            if ((c0 == 'S' && strncmp(s, "Space", 5) == 0) ||
                (c0 == 'I' && strncmp(s, "International", 13) == 0) ||
                (c0 == 'L' && strncmp(s, "Language", 8) == 0)) result = YES;
        }
    }
    if (!result) result = OKIsBlurClass([v class]) && width >= OKSpaceMinWidth;
    objc_setAssociatedObject(v, &kSpaceCacheKey,
        @[[NSValue valueWithPointer:(__bridge void *)tree], @(result), @(width)],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

static BOOL OKNeedsPaint(UIView *v) {
    if (!OKIsBlack(v.backgroundColor)) return YES;
    for (UIView *sub in v.subviews) {
        if (OKIsBlurClass([sub class]) && !OKIsBlack(sub.backgroundColor)) return YES;
    }
    return NO;
}

// 一遍后序遍历：清模糊层 + 涂黑，返回是否真的改过
static BOOL OKPaintDeep(UIView *v, int depth) {
    if (depth > OKPaintDepthMax) return NO;
    BOOL painted = NO;
    for (UIView *sub in v.subviews) {
        if (OKPaintDeep(sub, depth + 1)) painted = YES;
    }
    if (!OKIsBlurClass([v class])) return painted;
    if (!OKIsBlack(v.backgroundColor) && !OKHasLabel(v, 0)) {
        if ([v respondsToSelector:kSelEffects]) {
            ((void (*)(id, SEL, id))objc_msgSend)(v, kSelEffects, nil);
        }
        OKSetBG(v, OKBlack());
        painted = YES;
    }
    return painted;
}

static char kRepassKey;      // 同一只键只补刷一次
static BOOL okBusy = NO;     // 防重入：改底色会触发新一轮 layout

static void OKApply(UIView *v) {
    if (!v || okBusy) return;
    if (!OKIsSpaceKey(v)) return;
    if (!OKIsDark(v)) return;
    if (!OKNeedsPaint(v)) return;

    okBusy = YES;
    @try { OKPaintDeep(v, 0); } @finally { okBusy = NO; }

    // 键类可能在本轮 runloop 稍后把底色写回去，异步补刷一次即可
    if (!objc_getAssociatedObject(v, &kRepassKey)) {
        objc_setAssociatedObject(v, &kRepassKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        dispatch_async(dispatch_get_main_queue(), ^{ OKApply(v); });
    }
}

#pragma mark - 逐类挂钩：每类独占 original，super 回调不会回到同一跳板

static CFMutableSetRef okHookedClasses = NULL;

static BOOL OKMarkHooked(Class c) {          // YES = 首次挂钩
    if (!okHookedClasses) okHookedClasses = CFSetCreateMutable(NULL, 0, NULL);
    if (CFSetContainsValue(okHookedClasses, (const void *)c)) return NO;
    CFSetAddValue(okHookedClasses, (const void *)c);
    return YES;
}

static void OKHookKeyClass(Class c) {
    if (!c || !OKMarkHooked(c)) return;
    unsigned int cnt = 0;
    Method *list = class_copyMethodList(c, &cnt);
    if (!list) return;
    SEL sel = @selector(layoutSubviews);
    for (unsigned int i = 0; i < cnt; i++) {
        if (method_getName(list[i]) != sel) continue;
        void (*orig)(id, SEL) = (void (*)(id, SEL))method_getImplementation(list[i]);
        void (^tramp)(id) = ^(id self) {
            orig(self, sel);
            OKApply((UIView *)self);
        };
        method_setImplementation(list[i], imp_implementationWithBlock(tramp));
        break;
    }
    free(list);
}

static void OKScanKeyClasses(void) {
    if (!kClsKeyView) return;
    // 只挂钩基类 UIKBKeyView。
    // 不再用 objc_getClassList 全量枚举：该 API 会强制 realize 进程内所有未初始化类，
    // 在 SwiftUI 应用（如 TestFlight）启动早期会提前 realize 元数据尚未就绪的 Swift 类，
    // 导致空指针崩溃（EXC_BAD_ACCESS KERN_INVALID_ADDRESS at 0x0）。
    // 子类若自行覆写了 layoutSubviews，由其自身实现负责；基类钩子覆盖未覆写的键视图。
    OKHookKeyClass(kClsKeyView);
}

#pragma mark - 安装

static BOOL okInstalledDisplay, okInstalledPred, okInstalledDock, okInstalledInput, okInstalledEffect;

static void OKInstallHooks(void) {
    OKResolveSymbols();
    if (!okInstalledDisplay && kClsUIKeyboard) {
        orig_displayLayer = (void (*)(id, SEL, id))
            OKSwapOwn(kClsUIKeyboard, sel_registerName("displayLayer:"), (IMP)hook_displayLayer);
        okInstalledDisplay = orig_displayLayer != NULL;
    }
    if (!okInstalledPred) {
        Class pred = NSClassFromString(@"UIPredictionViewController");
        if (pred) {
            orig_suggestions = (id (*)(id, SEL))
                OKSwapOwn(pred, sel_registerName("_currentTextSuggestions"), (IMP)hook_suggestions);
            okInstalledPred = orig_suggestions != NULL;
        }
    }
    if (!okInstalledDock) {
        Class dock = NSClassFromString(@"UIKeyboardDockView");
        if (dock) {
            orig_dockLayout = (void (*)(id, SEL))
                OKSwapOwn(dock, @selector(layoutSubviews), (IMP)hook_dockLayout);
            okInstalledDock = orig_dockLayout != NULL;
        }
    }
    if (!okInstalledInput) {
        Class input = NSClassFromString(@"UIInputView");
        if (input) {
            orig_inputLayout = (void (*)(id, SEL))
                OKSwapOwn(input, @selector(layoutSubviews), (IMP)hook_inputLayout);
            okInstalledInput = orig_inputLayout != NULL;
        }
    }
    if (!okInstalledEffect) {
        Class effect = NSClassFromString(@"UIKBVisualEffectView");
        if (effect) {
            orig_effectLayout = (void (*)(id, SEL))
                OKSwapOwn(effect, @selector(layoutSubviews), (IMP)hook_effectLayout);
            okInstalledEffect = orig_effectLayout != NULL;
        }
    }
    OKScanKeyClasses();
}

__attribute__((constructor)) static void OKEntry(void) {
    // 注入面为全部 UIKit 进程（键盘在进程内渲染，无法只注入 SpringBoard）：
    // constructor 只排队到主队列，钩子等键盘相关类出现后才装，装不上有限重试。
    dispatch_async(dispatch_get_main_queue(), ^{
        OKInstallHooks();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(OKRescanShort * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ OKInstallHooks(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(OKRescanLate * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ OKInstallHooks(); });
    });
}
