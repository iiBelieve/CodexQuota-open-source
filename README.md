# CodexQuota

**macOS 菜单栏中的 Codex 订阅额度与 OpenAI API 用量查看器。**  
A local macOS menu bar utility for Codex subscription quota and OpenAI API usage estimates.

CodexQuota is an independent community project, not an official OpenAI product or a method of increasing or bypassing account limits.

## 功能 / Features

- 实时查看 Codex 额度：通过已登录的本地 Codex CLI `app-server` 读取额度；实时查询失败时显示最近的本地会话额度快照和数据时间。
- API 支出估算：选择性使用自己的组织 Admin API Key 查询 OpenAI 官方 Costs 和 Usage API，按 UTC 日桶合并已结算和当日估算数据，避免重复叠加。原版本默认以每月 18 日作为预算周期，并预留 1 美元缓冲。
- 菜单栏自定义：用量圆环、百分比、预算余额、重置时间、低额度和低余额通知。
- 5 分钟后台刷新 API 余额，休眠唤醒或手动刷新时重新查询。

**Subscription quota and API spend are different.** API Costs can lag and the balance displayed here is an estimate, not an official prepaid balance or a spending cap.

## 安装 / Build

Requirements: macOS 13+, Xcode Command Line Tools / Swift, and the Codex CLI installed and signed in to your own account. The app uses native macOS frameworks.

```sh
git clone https://github.com/iiBelieve/CodexQuota-open-source.git
cd CodexQuota-open-source
./build.sh
open dist/CodexQuota.app
```

The build script puts the app in `dist/`, does not overwrite an existing installation, and runs an offline API-cost calculation self-test. Local ad-hoc signing is the default; set `CODESIGN_IDENTITY` to your own trusted signing identity if needed. A new signature may require you to approve Keychain access again.

Use `codex login status` to confirm that the official Codex CLI is signed in. API usage is optional: in Preferences, enter your own organization Admin API Key and budget. Do not use an organization key unless authorized by the organization owner.

## 隐私和安全 / Privacy and security

- Subscription quota is read from the local Codex app-server and, as a fallback, local session records. The app reads limited JWT claims from the local auth file to identify the account and plan; it does not send that token to a third-party service.
- The optional organization Admin API Key is stored in macOS Keychain and used for official OpenAI API endpoints. All example records in this repository are demonstration data, not account credentials.
- Never publish your auth file, session logs, Keychain exports, or API keys. Keep screenshots free of account details. Do not paste sensitive information into issues.
- This tool does not reset quotas, create subscriptions, or automate account switching.

## 项目结构 / Structure

- `src/main.swift` — app lifecycle, menu, display, refresh and notifications
- `src/CodexQuotaCore.swift` — local quota data and Codex app-server client
- `src/OpenAIUsage.swift` — costs/usage API, Keychain and calculation
- `src/Graphics.swift` / `src/SettingsWindow.swift` — native UI and preferences
- `schemas/`, `examples/`, `docs/` — local provider/account usage contract
- `build.sh` — compile, local sign and offline self-test
- `watch-chatgpt.sh` — optional local watcher; not installed or executed by the build

## Contributing

Issues and pull requests are welcome. Please include your macOS and Codex CLI versions, expected and actual behavior, and a minimal reproduction without credentials. For cost-calculation changes, include an offline fixture and extend the self-test. The maintainer reviews contributions as time permits.

## License

MIT. The project includes an original generic gauge icon; OpenAI, ChatGPT and Codex are referred to only to describe compatibility. No official OpenAI logo or third-party brand icon is distributed with this repository.
