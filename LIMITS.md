# 原生相机限制 vs 本 App（iPhone 17 Pro Max）

核实来源：Apple 官方支持文档《About Apple ProRAW》（support.apple.com/119916）、
iPhone 17 Pro Max 技术规格（support.apple.com/125091）、iPhone 使用手册（实况照片/高级相机设置）、
AVFoundation API 规则（AVCapturePhotoOutput 头文件注释）。

| # | 原生相机限制 | 本 App 改没改 | 说明 |
|---|---|---|---|
| 1 | ProRAW 不能实况照片 | 改不了 | AVFoundation 硬规则：ProRAW 时 livePhotoMovieFileURL 必须为 nil，系统写死 |
| 2 | ProRAW 不能人像模式 | 部分改 | 人像虚化渲染改不了（ProRAW 时人像遮罩被系统自动关）；但 HEIC 12MP 普通拍照可嵌入深度+人像遮罩，相册里可后期调虚化，原生要进人像模式才给 |
| 3 | 48MP 只有主摄 1x，超广角/长焦降 12MP | 改了（请求层面） | 17 Pro Max 三摄都是 48MP 传感器；本 App 每颗镜头都按它支持的最大尺寸请求。原生文档那条是 14 Pro 时代的口径。系统最终给多少以实际保存像素为准，界面会显示 |
| 4 | 开闪光灯/夜间模式/微距降 12MP | 闪光：改了（请求层面）；夜间：改不了 | 开内置闪光也照样请求最大尺寸，系统若降级界面显示实际值。夜间模式多帧合成没有公开 API，第三方做不了；替代是手动长快门 |
| 5 | HEIF Max / ProRAW 不能实况；实况只有 12MP | 改不了 | 同 #1，实况只在 HEIC 12MP 档提供，界面明示 |
| 6 | 默认 24MP，48MP 要去设置里开分辨率控制 | 改了 | 本 App 格式档位直接选，不用去系统设置；注：24MP 档第一版没做（需延迟交付管线），有 12/48 两档 |
| 7 | 没有手动快门/ISO/白平衡（只有曝光补偿） | 改了 | AVFoundation 开放手动曝光与白平衡锁定，本 App 已做。光圈物理固定，谁都改不了 |
| 8 | 变焦时分辨率下降 | 部分改 | 变焦是裁切，像素数必然降，物理规律；本 App 变焦时仍请求最大尺寸 |
| 9 | ProRAW 12MP 约 25MB、48MP 约 75MB | 改不了 | 文件体积是格式本身的 |
| 10 | 实况照片与夜间模式互斥、闪光关夜间 | 不适用 | 本 App 没有夜间模式，无此互斥；实况+闪光可同开 |

## 已知未验证项
- 代码在本机（Linux）只做了语法级检查，未在真机运行。48MP/ProRAW/实况的实际输出
  必须装到 iPhone 17 Pro Max 上实测，界面已做「实际保存约 xxMP」显示用来核对。
- 编译 IPA 需要 macOS + Xcode，本机没有；工程带 GitHub Actions 工作流，
  推到 GitHub 后自动编译未签名 IPA。
