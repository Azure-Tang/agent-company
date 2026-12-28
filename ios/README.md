# Agent Company · iPhone

用 Xcode 打开 `ios/AgentCompany.xcodeproj`，选择共享方案 **AgentCompany** 和 iOS 17 或更新版本的设备，点击运行。工程自带 SwiftUI 客户端、应用图标和 XCTest，无需生成工程或安装额外的 iOS 依赖。真机运行时，在应用目标的 **Signing & Capabilities** 选择开发团队，按需修改 Bundle Identifier。

也可以在 GitHub **Actions → iOS simulator** 中打开一次成功的分支构建，下载 **AgentCompany-Simulator**。解压至出现 `AgentCompany.app`，拖到 Mac 上正在运行的 iPhone 模拟器即可安装。这个构建包仅适用于模拟器；真机需用自己的开发团队签名。

## 连接公司

1. 启动本仓库版本的服务，确保手机能访问它。填写公司根地址，例如 `https://company.example.com:8443`。不带路径、查询参数或用户名密码。
2. 开启认证时填写服务端配置的 `AGENT_COMPANY_AUTH_TOKEN`，否则留空。点击「连接公司」。
3. 在 CEO 对话中派活、看结果、处理待拍板项。顶部圆箭头同步状态；右上角 `…` 可切换公司或退出。网页「系统 → 定时与运行 → 退出登录」也会退出原生会话。

真机只接受受系统信任的 HTTPS。反向代理应保留 `Host`，设置 `X-Forwarded-Proto: https`，透传 `Set-Cookie`，并关闭 `/api/events` 的响应缓冲。模拟器还允许 `http://127.0.0.1`、`http://localhost` 和 `http://[::1]`，可指定端口。

**会话和草稿。** 应用先读取 `/api/auth/status`，仅在需要认证时向同一地址的 `/api/auth/login` 提交令牌，不跟随重定向。令牌按协议、主机和端口保存在本机钥匙串。控制台使用独立临时网页存储，等待写入不可由脚本读取的会话 Cookie 后才加载。用户点开的站外链接由系统浏览器处理。退出或换站立即清除本地登录状态，并尝试向原站发送退出请求。

前台通过事件流实时更新，回到前台时在原页面补读状态、恢复事件流，保留编辑内容，不重发任务或拍板。断线时可点「重试」。应用在后台可能被系统挂起，本版没有锁屏推送。草稿仅存于当前网页会话，退出、会话失效或系统终止进程后不能恢复。

## 模拟器测试

在 macOS 安装 Xcode 15 或更新版本和 iOS 模拟器。以下命令从仓库根目录执行。先用 `xcrun simctl list devices available` 找到目标 iPhone 的 UDID，再运行默认离线测试：

```sh
export DEVICE_ID='替换为模拟器 UDID'
xcodebuild test -project ios/AgentCompany.xcodeproj -scheme AgentCompany \
  -destination "platform=iOS Simulator,id=$DEVICE_ID"
```

默认测试覆盖地址校验、跳转策略、登录与 Cookie、钥匙串、换站、取消迟到请求、退出重启和前后台切换。保留模拟器默认签名，以便测试真实钥匙串。成功时 `xcodebuild` 退出码为 `0`，输出 `TEST SUCCEEDED`。

**联调测试**使用独立的模拟公司。需要 Node.js 24 或更新版本和仓库依赖。新开终端，保持服务运行：

```sh
export AGENT_HQ_DIR="$(mktemp -d)"
npm run init -- --mock
AGENT_COMPANY_AUTH_TOKEN=ios-fixture-token HOST=127.0.0.1 PORT=4310 node src/server.mjs
```

回到已设置 `DEVICE_ID` 的终端，用模拟器默认签名运行：

```sh
xcodebuild test -project ios/AgentCompany.xcodeproj -scheme AgentCompany \
  -destination "platform=iOS Simulator,id=$DEVICE_ID" -parallel-testing-enabled NO \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) IOS_INTEGRATION'
```

确认 `ConsoleIntegrationTests` 通过：原生登录后由 WKWebView 读取受保护状态，在聊天框给模拟 CEO 发任务并看到回复，模拟切后台再返回，检查草稿与提交次数，点击网页选项完成拍板，最后从网页退出并验证本地清理。测试结束后在服务终端按 `Ctrl+C`。
