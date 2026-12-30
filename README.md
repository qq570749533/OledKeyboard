# OledKeyboard 深色纯黑键盘

OledKeyboard 深色纯黑键盘：深色模式下系统键盘背景显示为纯黑（thin arm64e / RootHide）

## 基本信息

- 包名：`com.dvntm.oledkeyboards`
- 当前版本：`0.0.6`
- 架构：`iphoneos-arm64e`
- 依赖：`mobilesubstrate (>= 0.9.5000)`
- 构建：GitHub Actions，Intel 免 brew（macos-15-intel）

## 详细说明

深色模式下把系统键盘背景刷成纯黑（OLED 纯黑），并补齐底部空格 / 语言键、表情搜索面板、自动填充面板、预测栏、Dock 与模糊层的配色处理。

## 工程结构

- `Tweak.m` — 修复后的完整源码（纯 Objective-C，单一 dylib；主体 5 个钩子 + 空格键修复已合并在这一个文件里）。
- `Makefile` — Theos 打包配置，单切片 arm64e。
- `control` — 包元数据（`com.dvntm.oledkeyboards`，与原包 `com.dvntm.oledkeyboard` 冲突互斥）。
- `OledKeyboard.plist` — 注入 Filter，目标进程 `com.apple.UIKit`。
- `upstream/` — 上游原始 `Tweak.x` 与原始 control，仅作对照，不参与编译。
- `.github/workflows/build.yml` — macOS runner 编译打包流程（可选）。

## 修复要点（相对上游）

1. 原 5 个 `%hook` 按作者语义重写为纯 Objective-C 运行时交换，不再依赖 Logos 预处理。
2. 并入「底部空格 / 语言键立刻变黑」的修复：键名按 `Space / International / Language` 前缀判定，宽体模糊键兜底；清模糊层 + 一遍后序遍历涂黑，避免把候选文字一起涂黑。
3. 每个类只挂钩一次（`CFSet` 去重），重复扫描不再叠加跳板、不再重复执行修复。
4. 模糊层类判定用 `CFDictionary` 全量记忆；颜色比较先比指针（`blackColor` 单例）再退化为 `CGColor` 比较。
5. 符号、类、方法实现在构造函数里一次解析，运行期不再做 `NSString` 查找。
6. 候选建议数组等返回值原样透传，避免调用方拿到野指针崩溃。

## 编译

本机无工具链时走 CI（`.github/workflows/build.yml`）；有 Theos 环境：

```sh
make clean
make package FINALPACKAGE=1
```

产物在 `packages/`。
