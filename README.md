# FlashCam 第一版

iOS 相机 App，以后配合 ESP32 蓝牙中转 + 神牛引闪器同步大灯。
第一版纯相机：手动快门/ISO/色温、等对焦停稳再曝光（引闪钩子已留）、
ProRAW 48/12MP、HEIC 48/12MP、实况（仅 HEIC 12MP）、三镜头切换、点按对焦、捏合变焦。

## 编译未签名 IPA（SideStore 自签用）
本机是 Linux 编不了 iOS。工程带 GitHub Actions 工作流：
1. 把本目录推到一个 GitHub 仓库（需要 GitHub 账号登录授权）
2. Actions 自动在 macOS runner 上用 XcodeGen 生成工程并编译
3. 在 Actions 运行结果里下载 FlashCam-unsigned.ipa
4. 用 SideStore 自签安装

限制对照表见 LIMITS.md。
