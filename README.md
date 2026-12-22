# 号码管 iOS 原生壳 App

全屏加载在线版 <https://kgdjcf624.github.io/haomaguan/>，用 CoreBluetooth 给网页补上
Web Bluetooth 接口，解决 iOS Safari / 主屏幕网页 App 不能蓝牙打印 TP66i 的问题。

- 网页改版（GitHub Pages 更新）后，App 下次打开自动是新版，**不用重装**（OTA）。
- 壳子只在蓝牙桥本身改动时才需要重新编译安装。
- 工程数据存在 App 内的 localStorage，和 Safari / Bluefy 里的数据互不相通，
  换过来前先在旧环境导出 JSON，再在 App 里导入。

## 在 Mac 上安装到 iPhone

1. Mac 上装 Xcode（App Store），并装 XcodeGen：
   ```bash
   brew install xcodegen
   ```
2. 在本目录生成工程并打开：
   ```bash
   cd haomaguan-app
   xcodegen generate
   open Haomaguan.xcodeproj
   ```
3. Xcode 左侧点 Haomaguan 工程 → TARGETS 的 Haomaguan → Signing & Capabilities：
   - 勾选 Automatically manage signing
   - Team 选你自己的 Apple ID（没有就点 Add Account 登录你的 Apple ID）
   - 如果提示 Bundle Identifier 已被占用，把 `com.kgdjcf624.haomaguan`
     改成你自己的唯一名字（比如加你的名字拼音）
4. iPhone 用数据线连 Mac，手机上点「信任这台电脑」。
   Xcode 顶部设备选你的 iPhone，点左上角 ▶ Run，App 就装到手机桌面了。
5. 第一次打开如果提示不受信任的开发者：
   iPhone 设置 → 通用 → VPN 与设备管理 → 选你的 Apple ID → 信任。
6. 打开「号码管」，点蓝牙连接时系统会弹蓝牙权限，点允许。
   选设备弹窗里点 TP66i（TP00 / SUPVAN）即可打印。

### 免费签名 7 天过期：用 SideStore 自动续签（推荐，免费永久）

用免费 Apple ID 签名装的 App，7 天后打不开。解决办法是
[SideStore](https://github.com/SideStore/SideStore)（AltStore 的分支）：
它在手机本机用本地 VPN 给 App 重新签名，后台定期自动刷新 7 天期限，
不用电脑常开、不用付费开发者账号。免费 Apple ID 最多同时装 3 个
侧载 App（SideStore 自己占 1 个，号码管占 1 个，够用）。

1. 按 SideStore 官网 https://sidestore.io 的指引，用电脑给手机装一次
   SideStore 并生成配对文件，装好 LocalDevVPN（只装这一次）。
2. 本仓库 GitHub Actions 每次构建都会产出未签名 IPA：
   仓库 → Actions → 最新一次 build → Artifacts 里下载
   `Haomaguan-unsigned-ipa`，解压得到 `Haomaguan-unsigned.ipa`。
3. 手机上打开 SideStore → My Apps → + → 选这个 IPA，
   用自己的 Apple ID 登录签名安装，「号码管」就到桌面了。
4. 之后 SideStore 后台自动续签；保险起见可再加一个快捷指令自动化：
   每周两次凌晨（手机充电+Wi-Fi 时）打开 LocalDevVPN → SideStore
   Refresh All。过期了也只是打不开，数据不丢，刷新一下就恢复。

不想用 SideStore 的话，老办法也行：连 Mac 在 Xcode 里再 Run 一次
（数据不会丢）。付费 Apple Developer 账号（99 美元/年）签的有效期 1 年。

## 结构

- `Haomaguan/HaomaguanApp.swift` — SwiftUI 入口
- `Haomaguan/WebViewController.swift` — 全屏 WKWebView、外部链接、下载导出、JS 弹窗
- `Haomaguan/BluetoothBridge.swift` — CoreBluetooth 扫描/连接/写/通知 + 原生选设备弹窗
- `Haomaguan/Resources/polyfill.js` — documentStart 注入的 Web Bluetooth 子集
  （只实现在线版实际用到的 API）
- `project.yml` — XcodeGen 工程定义（.xcodeproj 由它生成，不用手改）
- `.github/workflows/build.yml` — 代码推到 GitHub 后自动无签名编译检查

## 蓝牙桥说明

- 扫描时按网页 `requestDevice` 的 filters 过滤：名称前缀 TP / tp / SUPVAN 等，
  或广播服务匹配 TP66i 候选服务；「全扫」时列出附近全部设备。
- 写数据原样转发网页传来的分包（20/64/128 字节由网页决定），不改打印协议；
  有响应写串行等待回执，无响应写等系统可发送时再发。
- 通知数据、断开事件实时回传网页。
- 已选过的设备会记住，下次 `getDevices()` 可直接重连，不用再选。
