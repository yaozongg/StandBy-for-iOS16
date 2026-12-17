# StandBy Mode for iOS 16

把 iOS 17 的「待机显示（StandBy）」带到 **iOS 16 越狱 iPhone** 上的插件（插件名 StandByLite）。

吸上 MagSafe、出现充电标识后自动显示全屏待机画面并保持屏幕常亮（锁屏、解锁都会显示）；拔掉电源退出。锁屏时横放充电也会显示。触发方式可选：MagSafe / 锁屏横放（默认）、MagSafe + 横放、充电 + 横放、任何充电、横放即显示（无需充电）。显示时机参考原版：条件满足并且手机放稳不动 3 秒后出现（可调）。

> 在 iPhone 13 mini · iOS 16.2 · RootHide 越狱（Dopamine RootHide + ElleKit）上开发和实测。

---

## 功能

### 待机画面
| 样式 | 说明 |
|---|---|
| 时钟 + 日期 | 左边大号时间，右边星期、日期、电量 |
| 超大时钟 | 时间铺满屏幕 |
| 指针时钟 | 表盘 + 日期，可显示秒针 |
| 时钟 + 月历 | 左边时间，右边整月日历，今天高亮 |
| 极简 | 细体大字 |
| 电量 | 电量环 + 时钟 |

- **颜色**：白 / 橙 / 蓝 / 绿 / 自定义（系统取色器选主颜色、强调色、背景色）
- **夜间模式**：设定时段内整体变暗红色，晚上不刺眼
- **画面亮度**：只调待机画面自身明暗（叠加遮罩），**不改手机屏幕亮度**；白天、夜间分别记忆
- **OLED 防烧屏**：画面每分钟随机微移几个像素
- **12 / 24 小时制、显示秒**
- **时间**：接入电源（含 MagSafe）后几秒显示可选；屏幕常亮时长可选 1 分钟～8 小时或一直亮，到时屏幕熄灭但待机不退出

### 手势
| 操作 | 作用 |
|---|---|
| 左右滑 | 切换样式 |
| 上下滑 | 切换颜色 |
| 右侧边缘上下拖 | 调画面亮度 |
| 双指捏合 | 缩放时钟（60%–130%） |
| 单击 | 控制栏：夜间、秒、12/24 小时、亮度滑块（5 秒自动收起） |
| 双击 | 临时开关夜间模式 |
| 长按 | 暂时关闭待机（下次接上电源时恢复） |

每次调节都有提示气泡。

### Siri
- **「用‘嘿 Siri’唤醒」开关**：直接读写系统设置，与「设置 → Siri 与搜索」里的同名开关双向同步
- **Siri 出现时不退出待机**：待机画面放到 Siri 窗口正下方，Siri 浮在上面
- **Siri 小窗**：Siri 界面保持原排版，转正、缩小成待机右侧的小窗，时钟留在左边；大小可调
- **回答完自动隐去**：Siri 说完约 1.5 秒后对话框淡出，回到完整待机画面；追问时重新出现

### 设置
入口在系统「设置」主菜单，「显示与亮度」下面的 **待机显示**（插件自己插入主菜单，不受 SettingsRevamp 等整理插件影响）。所有功能都可单独开关。

---

## 系统要求
- iOS 16（开发于 16.2），越狱
- 打包为 **RootHide**（`iphoneos-arm64e`，文件按无前缀路径打包）
- 依赖：一个注入框架（ElleKit 等）。不依赖 Substrate 头文件，钩子用 Logos `internal` 生成器
- 「嘿 Siri」需先在系统里录入过声音；锁屏使用需打开「锁定时允许使用 Siri」

## 编译
需要 [Theos](https://theos.dev) 和 iOS 16 SDK（如 `iPhoneOS16.5.sdk`，放到 `$THEOS/sdks`）。

```bash
export THEOS=~/theos
make package FINALPACKAGE=1
# 生成 packages/com.local.standbylite_<版本>_iphoneos-arm64e.deb
```

> 注意：Theos 不支持路径中有空格，请放在没有空格的目录里编译。

## 安装
把 deb 拷到手机后：
```bash
sudo dpkg -i com.local.standbylite_*_iphoneos-arm64e.deb && killall Preferences; sbreload
```
或在 Filza 里点 deb 安装后注销。也可以从本仓库的 Releases 下载编好的 deb。

如果手机是 **rootless**（非 RootHide）越狱：把 `Makefile` 里加上 `THEOS_PACKAGE_SCHEME = rootless`，并把 `control` 的架构改成 `iphoneos-arm64`。

## 调试日志
插件把关键事件写到 `/var/mobile/Library/Logs/StandByLite.log`（RootHide 下从 SSH 看是 `/rootfs/var/mobile/Library/Logs/StandByLite.log`），包括使用了哪些系统接口、Siri 窗口层级等。

---

## 项目结构
```
Tweak.x              待机画面、手势、亮度、Siri 处理（注入 SpringBoard）
SettingsEntry.x      在「设置」主菜单插入入口（注入 Preferences）
SLShared.h           插件与设置页共用的常量、默认值、颜色工具
StandByLite.plist    注入过滤：SpringBoard + Preferences
prefs/               设置页（PreferenceBundle）
  SLRootListController.m   设置页、取色器、「嘿 Siri」同步开关
  Resources/Root.plist     设置项
control              包信息
```

## 实现要点（踩过的坑）
- **iPhone 上 SpringBoard 固定竖屏**：待机画面自己用 transform 旋转；朝向用加速度计判断，不受竖排方向锁定影响，只在充电时开启以省电
- **保持常亮**：定时调用 `SBIdleTimerGlobalCoordinator -resetIdleTimer`
- **SpringBoard 里改 `UIScreen.brightness` 不生效**：改为只调待机画面自己的遮罩，不碰系统亮度
- **RootHide 路径**：插件实际从 `.jbroot-XXXX/usr/lib/TweakInject/` 加载，设置包路径从 dylib 自身位置推算 `.jbroot-XXXX` 根目录
- **SettingsRevamp 会把插件设置收进分组**：改为钩 `PSUIPrefsListController -specifiers` 直接插到主菜单
- **Siri**：`SBAssistantController +isVisible` 判断是否显示；Siri 窗口 `SBAssistantWindow` 层级 1075，待机放 1074（锁屏 1050 之上）；iOS 16 已没有 `handleSiriButtonDownEventFromSource:`，所以不做手动唤起；用 `AVAudioSession isOtherAudioPlaying` 判断 Siri 是否说完
- **做不到的**：只喊「Siri」（不带「嘿」）唤醒依赖 iOS 17 的新语音唤醒模型，iOS 16 无法实现

## 为什么用 Objective-C 而不是 Swift
- 插件核心是钩系统、调用私有接口，Objective-C 的 `respondsToSelector:` + 动态调用写起来最直接，找不到接口时也容易降级
- Theos + Logos 是越狱插件最成熟的工具链，在 RootHide 上直接可用；Swift 需要 Orion，生态小、兼容性没那么有保障
- 注入 SpringBoard 的代码越少越稳，Objective-C 版只有几十 KB、无额外依赖
- 以后如果要做复杂的新表盘界面，可以只把那部分用 Swift/SwiftUI 写，和现有代码混编

## 版本记录
| 版本 | 内容 |
|---|---|
| 0.1 | 横屏大时钟、充电横放自动显示、常亮 |
| 0.2 | 6 种样式、配色与取色器、设置页；改为 RootHide 打包；设置入口放到主菜单 |
| 0.3 | 手势（滑动、边缘亮度、捏合、单击控制栏、双击夜间）、提示气泡、防烧屏；画面亮度改为只作用于待机画面 |
| 0.4 | Siri 出现时自动让开；去掉在 iOS 16 上无效的手动唤起 |
| 0.5 | 「嘿 Siri」开关与系统同步；Siri 浮在待机画面上方不退出；Siri 小窗 |
| 0.6 | Siri 小窗放大且可调；回答完自动隐去 |
| 0.6.1 | 插电（含 MagSafe）和横放时立即响应；Siri 回答完正式关闭 |
| 0.7 | 可设接入电源后几秒显示、屏幕常亮时长（分钟 / 小时）；横放判断适配后仰的 MagSafe 支架 |
| 0.7.1 | 屏幕常亮时长改为左右拖动的滑条 |
| 0.7.2 | 修复锁屏后吸上 MagSafe 判断不出横放：保留最后朝向、增加系统方向通知、亮屏重启加速度计 |
| 0.8 | 简化触发：只要在充电就显示，不再要求锁屏和横放；朝向只决定画面方向 |
| 0.8.1 | 触发方式三选一：MagSafe 充电（通过 IOKit 识别无线充电）/ 充电 + 横放 / 任何充电 |
| 0.8.2 | 默认触发加入“锁屏时横放充电也显示” |
| 0.9.0 | 新增触发“MagSafe + 横放”“横放即显示（无需充电）”；参考原版，条件满足并放稳 N 秒后才显示（默认 3 秒） |

## 免责声明
本项目与 Apple 无关。修改 SpringBoard 有一定风险，使用前请做好备份；出现问题可用越狱的安全模式卸载。
