# VowKy 审查须知（给交叉审查员；≤40 行，项目方维护）
VowKy 是 macOS 菜单栏语音输入与录音转写 App：本地模型识别，Sparkle 自动更新；deploy/ 脚本构建、签名、公证后把安装包发到 vowky.com 与 GitHub Release。
最坏的后果有两种：老用户自动更新拉到坏包或拉不到包（全体用户停更），或测试、发版流程改坏用户本机的历史库与录音。
## 在这个项目里，严重出错长这样
1. 部署顺序：appcast 先于制品可下载就广播，1.3.0 老用户自动更新 404 一整天；GitHub 大文件曾多次传一半留下空 Release
   （80122b3、5a0a881；deploy/deploy.sh 第 6 步与「校验 Release assets」段；现行第 5 步 appcast 早于第 6 步 GitHub 上传，已知未修）。
   新增或改动让 appcast 指向尚未确认可下载的制品（如把服务器 DMG 上传挪到 appcast 之后），或去掉上传后的 asset 就绪核验的，按严重报。
2. rsync --delete 缺排除保护：网站同步曾把服务器上不属于网站源的 appcast.xml 一并删掉，线上 /appcast.xml 404、所有用户停更
   （80122b3；deploy/deploy.sh 网站上传段的 --exclude='appcast.xml'）。
   新增或改动带 --delete 的同步，而目标目录里还有别的步骤写入的文件却没排除的，按严重报。
3. 签名时间戳与护栏：没有 Apple 安全时间戳的包拿不到系统「App 管理」的自更新豁免，用户点更新报错（SKIP_NOTARIZE 包曾用 --timestamp=none）；
   护栏里 `codesign … | grep -q` 在 pipefail 下遇 SIGPIPE，把带时间戳的包误判成没有（efbee2d；deploy/build.sh 的 codesign_timestamped、assert_secure_timestamp）。
   签名路径出现 --timestamp=none 或绕过 codesign_timestamped、护栏改回管道 grep -q、或放宽时间戳断言的，按严重报。
4. 测试宿主碰真实数据：单测宿主就是整个 App，启动即打开 ~/Library/Application Support/VowKy/history.db、扫描录音目录做崩溃恢复（会修写 WAV、删文件）；
   06-29 曾有测试把 10 行测试数据写进用户的真实历史库（VowKy/VowKy/AppState.swift 的 recordRecognitionResult 默认写 HistoryStore.shared；
   VowKy/VowKyTests/Integration/PipelineTests.swift 的 test49）。转写、录音完成路径上新增写库闭包默认直连 HistoryStore.shared（而不是默认 nil、
   由视图注入），或削弱测试隔离（VowKy/VowKy/Services/TestHostSandbox.swift 的单测宿主保护及其在 VowKyApp、AppDelegate、
   HistoryStore 里的调用，.claude/ship-ci.toml 测试命令里的 TEST_RUNNER_CFFIXED_USER_HOME）的，按严重报。
5. 音频采集死锁：AVAudioEngine 的 inputNode 首次绑定有框架内部锁序反转，会把整个 App 卡死且不恢复（2026-09-02；
   VowKy/VowKy/Services/MicCaptureBackend.swift 与 AudioRecorder.swift 头注释）。
   主进程重新引入 AVAudioEngine 采集，或在主线程同步等待音频后端启动、停止且不设时限的，按严重报。
6. entitlement 与架构：主 App 缺麦克风 entitlement 会被系统静默拒绝录音；只出 arm64 的包在 Intel Mac 上打不开
   （c0a6333、11170d8；deploy/build.sh 的 check_binary_archs、check_app_signature、sign_main_app）。
   去掉或放宽架构与 entitlement 校验、主 App 签名不带 VowKy/VowKy/VowKy.entitlements、或把 ONNX 重新链回主进程的，按严重报。
## 不要报
风格、命名、文档措辞；release notes 与网站文案。
## 跳过路径
design-mockups/、deploy/build/、VowKy/VowKy.xcodeproj/、VowKy/Libraries/。
## 格式要求
先报条数；每条带 `文件:行`，写清在什么场景下出什么错。
