# 不越狱注入：TrollStore + TrollFools

适用：iOS 14.0 – 16.6.1、17.0。
其中 15.5 以上需要 A12 及以后机型（iPhone XS / XR 起）。A11 及更老只能到 15.4.1。

## 一、装 TrollStore

按系统版本选安装器：

| 系统 | 安装器 |
|---|---|
| 14.0 – 15.4.1 | TrollInstallerX / Misaka |
| 15.5 – 16.6.1 | TrollRestore |
| 17.0 | TrollStar |

装完打开 TrollStore，看到 "TrollStore" 已安装、持久化正常即可。

## 二、装 TrollFools

从 GitHub `Lessica/TrollFools` 的 Releases 下 IPA，用 TrollStore 打开安装。
TrollFools 负责把 dylib 注入已安装的 App 并重签，不需要电脑。

## 三、编译 dylib

**没有 Mac（推荐）**：推到 GitHub，Actions 自动编。

```powershell
cd D:\Codex\2026-12-13\ele-order-snatch\ondevice\trollstore-tweak
git init
git add .
git commit -m "init"
git branch -M main
git remote add origin https://github.com/<你的账号>/<仓库>.git
git push -u origin main
```

推完去仓库的 Actions 页面，等 1-2 分钟，在 Artifacts 里下 `EleSnatch-dylib`。
CI 用的是一条 clang 命令，不需要 Theos：

```
xcrun --sdk iphoneos clang -arch arm64 -arch arm64e \
  -miphoneos-version-min=14.0 -dynamiclib -fobjc-arc -O2 \
  -framework UIKit -framework Foundation Snatch.m -o EleSnatch.dylib
```

**有 Mac**：`cd trollstore-tweak && ./build.sh`，产物就在当前目录。

**想用 Theos**：`export THEOS=~/theos && make`，产物在 `.theos/obj/`。

## 四、注入

1. 打开 TrollFools
2. 找到 **蜂鸟众包**
3. 点注入 → 选 `EleSnatch.dylib`
4. 确认后 TrollFools 会重签 App
5. 重新打开蜂鸟

> 如果 TrollFools 列表里没有蜂鸟（部分版本只列 TrollStore 安装的 App），
> 就先准备一份蜂鸟 IPA，用 TrollStore 装上，再对这份注入。

## 五、验证

注入成功后 App 能正常启动，行为跟之前一样；脚本在后台按 0.6s 一轮扫描。
想看日志：

- TrollFools 自带日志面板（部分版本）
- 或用 macOS Console / iMazing 看设备日志，过滤 `[snatch]`

## 六、参数

改 `Snatch.m` 顶部常量后重新编译：

```objc
static const double kRefreshSec = 0.6;
static const int kJitterMs = 250;
static const double kMinPrice = 4.0;
static const int kMaxPickupM = 1500;
static const int kMaxDropM = 6000;
static NSString *const kPrefDir = @"";
static const BOOL kAutoGrab = YES;   // 第一次先改 NO，只看日志
static const int kMaxGrabPerMin = 6;
```

## 七、排错

| 现象 | 原因 |
|---|---|
| App 启动闪退 | 注入不兼容或风控检测，TrollFools 里移除注入 |
| 没有 `[snatch]` 日志 | dylib 没加载，检查 TrollFools 是否真的注入成功 |
| 有日志但不点 | `kAutoGrab` 是 NO，或所有单被阈值过滤 |
| 点不动 | 按钮不是 UIControl，看 `ondevice/frida_dump_ui.js` 的输出 |
| 确认弹窗没点 | 弹窗不是 UIAlertController，改 `ConfirmDialog()` |

## 八、风险

- 重签会改变 App 签名，部分风控 SDK 可能报异常。
- 抢单行为本身有账号风险，先用 `kAutoGrab = NO` 观察一天。
- iOS 升级会掉 TrollStore，别手贱更新系统。
