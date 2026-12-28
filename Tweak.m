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
    if (kResolved) return;
    kResolved = YES;

    kSelDark                 = NSSelectorFromString(@"_mapkit_isDarkModeEnabled");
    kSelVCForAncestor        = NSSelectorFromString(@"_viewControllerForAncestor");
    kSelActiveKeyboard       = NSSelectorFromString(@"activeKeyboard");
    kSelEffects              = NSSelectorFromString(@"setBackgroundEffects:");
    kSelKey                  = NSSelectorFromString(@"key");
    kSelName                 = NSSelectorFromString(@"name");

    kClsUIKeyboard           = NSClassFromString(@"UIKeyboard");
    kClsKeyView              = NSClassFromString(@"UIKBKeyView");
    kClsEmojiSearchInputView = NSClassFromString(@"TUIEmojiSearchInputView");
    kClsAutoFillInputView    = NSClassFromString(@"_SFAutoFillInputView");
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

// 底色未变不写：写 backgroundColor 会触发重绘/layout，稳态 layout 时纯浪费。
static inline void OKSetBgIfChanged(UIView *v, UIColor *color) {
    if (v.backgroundColor != color) v.backgroundColor = color;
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
    OKSetBgIfChanged(v, OKIsDark(v) ? OKBlack() : OKClear());
}

#pragma mark - 钩子：UIPredictionViewController

static id (*orig_suggestions)(id, SEL);

static id hook_suggestions(id self, SEL _cmd) {
    UIView *keyboard = nil;
    if (kClsUIKeyboard && [kClsUIKeyboard respondsToSelector:kSelActiveKeyboard]) {
        keyboard = ((id (*)(id, SEL))objc_msgSend)((id)kClsUIKeyboard, kSelActiveKeyboard);
    }
    UIColor *color = (keyboard && OKIsDark(keyboard)) ? OKBlack() : OKClear();
    OKSetBgIfChanged([(UIViewController *)self view], color);
    if (keyboard) OKSetBgIfChanged(keyboard, color);

    // 原方法返回 id（候选建议数组），必须原样透传，否则调用方拿到野指针直接崩
    return orig_suggestions ? orig_suggestions(self, _cmd) : nil;
}

#pragma mark - 钩子：UIKeyboardDockView

static void (*orig_dockLayout)(id, SEL);

static void hook_dockLayout(id self, SEL _cmd) {
    if (orig_dockLayout) orig_dockLayout(self, _cmd);
    UIView *v = (UIView *)self;
    OKSetBgIfChanged(v, OKIsDark(v) ? OKBlack() : OKClear());
}

#pragma mark - 钩子：UIInputView（只管表情搜索面板 / 自动填充面板）

static void (*orig_inputLayout)(id, SEL);

static CFMutableDictionaryRef okInputMemo = NULL;

static void hook_inputLayout(id self, SEL _cmd) {
    if (orig_inputLayout) orig_inputLayout(self, _cmd);
    UIView *v = (UIView *)self;
    Class c = [v class];
    // 子类判定按 Class 指针记忆（类层级不变），免每次 layout 走超类链。
    if (!okInputMemo) okInputMemo = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    const void *slot = CFDictionaryGetValue(okInputMemo, (const void *)c);
    BOOL hit;
    if (slot) {
        hit = slot == (const void *)1;
    } else {
        hit = (kClsEmojiSearchInputView && [c isSubclassOfClass:kClsEmojiSearchInputView]) ||
              (kClsAutoFillInputView    && [c isSubclassOfClass:kClsAutoFillInputView]);
        CFDictionarySetValue(okInputMemo, (const void *)c, hit ? (const void *)1 : (const void *)2);
    }
    if (hit) OKSetBgIfChanged(v, OKIsDark(v) ? OKBlack() : OKClear());
}

#pragma mark - 钩子：UIKBVisualEffectView（原插件去模糊背景）

static void (*orig_effectLayout)(id, SEL);

static char kEffectSigKey;

static void hook_effectLayout(id self, SEL _cmd) {
    if (orig_effectLayout) orig_effectLayout(self, _cmd);
    UIView *v = (UIView *)self;
    if (!OKIsDark(v)) return;
    // setBackgroundEffects:nil 每轮 layout 都发；外观(trait)与尺寸未变时跳过，
    // 外观切换/键盘类型变化改变尺寸或 trait 后自动重做。
    // 签名以整数冒充指针存关联对象（只比相等、从不解引用），免每轮 layout 分配 NSNumber。
    uintptr_t sig = (uintptr_t)v.traitCollection.userInterfaceStyle * 1000003u +
                    (uintptr_t)(v.bounds.size.width * 2) * 1009u +
                    (uintptr_t)(v.bounds.size.height * 2) + 1;
    if (objc_getAssociatedObject(v, &kEffectSigKey) != (id)sig) {
        objc_setAssociatedObject(v, &kEffectSigKey, (id)sig, OBJC_ASSOCIATION_ASSIGN);
        if ([v respondsToSelector:kSelEffects]) {
            ((void (*)(id, SEL, id))objc_msgSend)(v, kSelEffects, nil);
        }
    }
    OKSetBgIfChanged(v, OKBlack());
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

static NSString *OKKeyName(UIView *v) {
    if (![v respondsToSelector:kSelKey]) return nil;
    id tree = OKSend(v, kSelKey);
    if (!tree || ![tree respondsToSelector:kSelName]) return nil;
    id n = OKSend(tree, kSelName);
    return [n isKindOfClass:[NSString class]] ? (NSString *)n : nil;
}

// 空格 / 语言键：键名以 Space、International、Language 开头，
// 或本身是宽体模糊键（26 键底部那片米色就是它）
static BOOL OKIsSpaceKey(UIView *v) {
    NSString *n = OKKeyName(v);
    NSUInteger len = n.length;
    if (len > 0 && len <= OKNameMaxLen) {
        const char *s = n.UTF8String;
        if (s) {
            char c0 = s[0];
            if (c0 == 'S' && strncmp(s, "Space", 5) == 0) return YES;
            if (c0 == 'I' && strncmp(s, "International", 13) == 0) return YES;
            if (c0 == 'L' && strncmp(s, "Language", 8) == 0) return YES;
        }
    }
    return OKIsBlurClass([v class]) && v.frame.size.width >= OKSpaceMinWidth;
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
    if ([v respondsToSelector:kSelEffects]) {
        ((void (*)(id, SEL, id))objc_msgSend)(v, kSelEffects, nil);
    }
    if (!OKIsBlack(v.backgroundColor) && !OKHasLabel(v, 0)) {
        v.backgroundColor = OKBlack();
        painted = YES;
    }
    return painted;
}

static char kRepassKey;      // 同一只键只补刷一次
static char kSpaceNameKey;   // 空格键判定签名：键名对象（比指针）+ 宽体桶/类打包值
static char kSpaceSigKey;
static char kSpaceVerdictKey;
static BOOL okBusy = NO;     // 防重入：改底色会触发新一轮 layout

// 每键每次 layout 的完整判定（key/name msgSend + UTF8 前缀 + dark + 子树）
// 改为签名缓存：键名对象指针、宽体桶（>=100pt）、类三者未变时复用上次结论。
// 非空格键（绝大多数）命中缓存后直接返回，不再查 dark/子树；空格键仍每轮
// 查 dark + OKNeedsPaint，保证系统回写底色/外观切换时能及时重涂。
// 键被复用为别的键时键名对象通常换新指针，签名失效自动重判；若系统原地
// 改同一 NSString 内容（极罕见），最迟在下次换键/改尺寸时纠正。
static BOOL OKIsSpaceKeyCached(UIView *v) {
    NSString *name = OKKeyName(v);
    BOOL wide = v.frame.size.width >= OKSpaceMinWidth;
    uintptr_t packed = ((uintptr_t)[v class] >> 4) ^ (wide ? 1 : 0);
    id sig = objc_getAssociatedObject(v, &kSpaceSigKey);
    if (sig && objc_getAssociatedObject(v, &kSpaceNameKey) == name &&
        [sig unsignedLongLongValue] == (unsigned long long)packed) {
        return [objc_getAssociatedObject(v, &kSpaceVerdictKey) boolValue];
    }
    BOOL verdict = OKIsSpaceKey(v);
    // 保留键名对象防指针复用误判（旧对象释放后新对象落在同地址）。
    objc_setAssociatedObject(v, &kSpaceNameKey, name, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(v, &kSpaceSigKey, @(packed), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(v, &kSpaceVerdictKey, @(verdict), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return verdict;
}

static void OKApply(UIView *v) {
    if (!v || okBusy) return;
    if (!OKIsSpaceKeyCached(v)) return;
    if (!OKIsDark(v)) return;
    if (!OKNeedsPaint(v)) return;

    okBusy = YES;
    OKPaintDeep(v, 0);
    okBusy = NO;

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

__attribute__((constructor)) static void OKEntry(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        OKResolveSymbols();

        Class pred   = NSClassFromString(@"UIPredictionViewController");
        Class dock   = NSClassFromString(@"UIKeyboardDockView");
        Class input  = NSClassFromString(@"UIInputView");
        Class effect = NSClassFromString(@"UIKBVisualEffectView");

        if (kClsUIKeyboard) {
            orig_displayLayer = (void (*)(id, SEL, id))
                OKSwapOwn(kClsUIKeyboard, sel_registerName("displayLayer:"), (IMP)hook_displayLayer);
        }
        if (pred) {
            orig_suggestions = (id (*)(id, SEL))
                OKSwapOwn(pred, sel_registerName("_currentTextSuggestions"), (IMP)hook_suggestions);
        }
        if (dock) {
            orig_dockLayout = (void (*)(id, SEL))
                OKSwapOwn(dock, @selector(layoutSubviews), (IMP)hook_dockLayout);
        }
        if (input) {
            orig_inputLayout = (void (*)(id, SEL))
                OKSwapOwn(input, @selector(layoutSubviews), (IMP)hook_inputLayout);
        }
        if (effect) {
            orig_effectLayout = (void (*)(id, SEL))
                OKSwapOwn(effect, @selector(layoutSubviews), (IMP)hook_effectLayout);
        }

        OKScanKeyClasses();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(OKRescanShort * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ OKScanKeyClasses(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(OKRescanLate * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ OKScanKeyClasses(); });
    });
}