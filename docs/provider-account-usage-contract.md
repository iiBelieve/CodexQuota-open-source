# 本机 OpenAI API 用量与计费数据约定

**版本：** `1.0`（草案）
**范围：** 只收集和汇总通过 OpenAI API 产生、应计入 OpenAI API 账单的使用量与费用。Pi、WorkBuddy、Trae 等可以作为生产者；CodexQuota 或其他应用可以作为消费者。**Codex/ChatGPT 订阅额度、订阅窗口，以及其他 provider 的账单都不属于本约定。**

机器格式见 [`../schemas/provider-account-usage.schema.json`](../schemas/provider-account-usage.schema.json)；脱敏样例位于 [`../examples/ai-usage/v1/`](../examples/ai-usage/v1/)。

## 1. 共享目录发现与布局

优先使用环境变量 `AI_USAGE_HOME` 指定共享数据根目录。未设置时，使用以下当前用户数据目录：

- macOS / Linux：`${XDG_DATA_HOME:-$HOME/.local/share}/ai-usage`
- Windows：`%LOCALAPPDATA%\AIUsage`

所有参与应用必须解析到同一个绝对路径。该目录是**本机、当前用户的数据目录**，不是公网目录、云服务、仓库目录或默认网络共享盘。建议目录权限 `0700`、文件权限 `0600`，不要同步到公共云盘。

v1 布局：

```text
$AI_USAGE_HOME/
  v1/
    accounts/<platform>/<account-id>.json
    usage/YYYY-MM/<platform>/<account-id>.json
```

- 每个平台只写自己拥有的 platform/account 文件；不要让多个平台同时改一个公共汇总文件。
- `accounts/` 文件是 `kind: "account"` 文档，描述一个 OpenAI API 连接。
- `usage/` 文件是 `kind: "usage"` 文档，描述该连接在该 UTC 月份的用量记录。该文件可包含多个事件或一个稳定 ID 的月度聚合记录。
- 写者在目标目录内写临时文件后原子替换自己拥有的文件；文件名中的月份取记录时间范围开始时刻的 UTC 月份。
- `account-id` 是本机共享层稳定、非敏感的连接 ID，不得含 key、邮箱或可登录凭据。记录 `id` 是稳定事件 ID：重试复用同一 ID，更新聚合记录时替换同一 ID，不要重复追加。
- 消费者扫描文档、按 schema 校验并按记录 ID 幂等去重。未知或无效数据需标出来，不得静默当成 0。

本契约定义数据格式与读写约定；**当前 CodexQuota 尚未实现该目录的读写器**。

## 2. 安全与计费范围

共享文件严禁出现 API key、token、refresh token、cookie、密码、Authorization header、私钥、OAuth code、可重放 URL 或其他可直接访问账户的凭据；不得把 secret 塞进自由文本、模型名或 ID。凭据仍由各平台自己的 Keychain / credential store 管理。

如确有必要，`auth.credentialRef` 只能是所属应用本地安全存储中的定位符，不是共享认证授权；不需要时省略。Schema 采用严格字段白名单（`additionalProperties: false`），不存在用于存放明文 credential 的字段。

只有确实通过 OpenAI API 产生的调用才可写入。OpenAI-compatible 第三方 endpoint、平台订阅、Codex/ChatGPT 套餐额度和其他 provider 的费用均不自动计入；只有可靠来源证明该使用计入 OpenAI API 账单时，才能标记为 OpenAI API。

## 3. 账户与事实来源

`account.provider.id` 固定为 `openai`，`billing.mode` 固定为 `api_usage`。`auth.method` 记录 `api_key`、`api_oauth` 或 `unknown`；认证方式本身**不能证明**哪一个组织或项目承担费用。endpoint 只写 host，例如 `api.openai.com`，不写 scheme、路径、query 或 credentials。

`billing.scopeId` / `identity.organization` / `identity.project` 只有在供应商 API、可信账户资料、可信 auth claim 或用户核实提供了稳定身份后才填写；否则省略并视为未知。不要从 provider 名、endpoint、model 或认证类型推断组织归属。

用量记录区分：

- `source.kind=openai_usage_api`：OpenAI Usage API 返回的使用量。
- `source.kind=openai_costs_api`：OpenAI Costs API 返回的官方费用聚合。
- `source.kind=platform_native`：Pi、WorkBuddy、Trae 等平台报告的调用统计/费用。
- `source.kind=session_log`：从平台本机会话日志提取的数据。
- `quality=fact` 表示来源直接报告，不代表它一定是最终发票金额；`quality=estimate` 表示本地按 token/模型价格估算；`platform_native` 表示平台自己的原生统计。

`range.start/end` 是金额或 tokens 覆盖的 UTC/RFC 3339 时间范围（默认右端不包含）；`observedAt` 是采集时刻。保存 `inputTokens`、`outputTokens`、`cachedInputTokens`、`totalTokens` 和 `requests` 等已知数据；未知就省略，不用 0 冒充未知。金额必须包含非负 `amount`、ISO 4217 三字母 `currency`、`basis` 和 `coverage`。

## 4. 重叠与统一计费规则

同一 OpenAI API 调用可能同时出现在 Pi/WorkBuddy/Trae 的本地记录、按 token 单价推算的估算值，以及 OpenAI Costs API 的汇总中。读取方不得盲目相加：

1. 仅对相同币种、已验证计费 scope 和可比时间范围的费用做汇总；不同币种必须先用带来源/时间的汇率转换。
2. 若 `coverageGroupId` 相同，或某条记录标记为 `included_in_other_record` / `includes_other_records`，必须按关联 ID 去重。一个官方 Costs 汇总覆盖本地事件时，只计官方金额；不能再把其下的本地估算累加。
3. 同一个 scope/时间段发生已确认重叠时，金额优先级为 `openai_costs_api + provider_reported`，其次 OpenAI API 明确报告的 per-request cost，再其次平台报告成本，最后才是本地估算。此优先级不能跨越不同账单 scope。
4. `coverage=standalone` 只表示有证据确认该笔金额与其他来源不重叠；`unknown` 不等于 standalone。组织/scope 不明或覆盖关系不明时，消费者必须把条目保留为“未确认/可能重叠”，不能宣称其和已知账单相加后的值是确定总额。
5. 不得仅凭 provider、模型、endpoint 或时间接近就自动去重。使用稳定 event ID、可靠 scope ID 或明确的 coverage/related-record 关系。

API 使用成本是金额；订阅额度百分比/token window 不属于这个协议，也不得转换成或加到 OpenAI API 美元余额。

## 5. 版本

文档 `schemaVersion` 固定为字符串 `"1.0"`。读取者校验版本和 schema；遇到不支持版本应明确报告，不能静默删除未知字段后写回。新增兼容字段需发布相应 Schema 和迁移说明；破坏性结构/语义变更升主版本。迁移保留记录 ID、source、range、quality、金额币种和 coverage 关系；不确定的映射写作 unknown，不伪造身份或精度。

## 6. 样例

`examples/ai-usage/v1/` 中的所有金额、时间和 ID 都是合成数据：

- `pi-openai-account.json` + `pi-openai-2026-11.json`：Pi 的 OpenAI API-key 连接及本地会话估算。
- `openai-costs-account.json` + `openai-costs-2026-11.json`：通过 Admin API 查询 OpenAI Costs 的独立连接和官方费用聚合。

样例故意不写组织 ID。即使两边都显示 `openai` 和 `api.openai.com`，若没有可靠的 `billing.scopeId`，消费者也不能断定 Pi 费用已包含在该 Costs 结果中；应将潜在重叠标为未知。若可靠确认两者属于同一 scope，再用 `coverageGroupId` 和 `relatedRecordIds` 明确表示包含关系。

Pi、WorkBuddy、Trae 等只要将**通过 OpenAI API 产生**的事件按此格式写入，就能被兼容消费者统一读取；本次只定义协议，不表示这些平台或 CodexQuota 已经有对应写入/读取实现。
