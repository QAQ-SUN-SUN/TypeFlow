# TypeFlow 台湾节点部署与调用关系

核查日期为 2026-12-11（UTC）。Google Compute Engine 的台湾节点位于 `asia-east1-b`，机型为 `e2-micro`。它与当前 ByteVirt VPS 均运行 TypeFlow 主机服务。Windows 和 iOS 客户端使用设置中保存的一个主机地址，本次核查未发现两台主机串联转发或客户端自动切换节点的配置。

## 台湾实例上的业务

| 服务 | 部署目录与监听端口 | 用途及核查结果 |
| --- | --- | --- |
| `typeflow-host.service` | `/opt/typeflow-host`，TCP 8788 | 对接 TypeFlow 客户端。健康接口报告版本 0.4.0、13 个模型配置，当前默认配置为 `vertex-3.5-flash-lite`，已启用访问令牌。配置数量不代表所有模型均已实测可用。 |
| `ai-translator-relay.service` | `/opt/ai-translator-relay`，TCP 18765 | 独立的 AI Translator 翻译后端。健康接口报告版本 0.1.0，当前提供方为 `cloud_translate`，引擎已就绪，已配置认证。 |

两项服务在核查时均由 systemd 管理并处于运行状态。Google Cloud 为带有 `typeflow-server` 标签的实例设置了这两个 TCP 端口的入站放行规则。从 ByteVirt 访问台湾两个端口的 `/health` 均成功。此次检查没有发送用户文本，也没有执行计费模型调用。

## 客户端请求如何流转

| 客户端或操作 | 请求路径 | 处理方 |
| --- | --- | --- |
| TypeFlow 拉取模型列表 | 向选定主机的 8788 端口请求 `GET /v1/profiles` | 该主机从自己的模型配置返回列表 |
| TypeFlow 改写文本 | 向同一主机请求 `POST /v1/transform` | 主机组装提示词，使用所选配置调用模型并流式返回结果；两台主机的默认配置均指向 Google Vertex AI 的 `aiplatform.googleapis.com` |
| AI Translator 翻译 | 桌面客户端可使用台湾 18765 端口的 `/v1` 作为 OpenAI 兼容 Base URL，调用 `/v1/chat/completions` | 翻译服务使用自己的认证和翻译引擎，也提供 `/translate/stream` 和 `/translate/batch` |

选择台湾主机后，TypeFlow 客户端直接访问台湾的 8788 端口。选择 ByteVirt 主机后，请求由 ByteVirt 处理。两台 TypeFlow 主机的模型配置均未指向另一台主机或翻译端口。台湾的两个项目共享虚拟机、网络和出站流量保护，各有独立进程、配置和接口。切换 TypeFlow 节点时，需要提供目标节点接受的令牌。本次未验证节点间的历史记录、用户记忆或配置同步。

客户端填写的是主机根地址，格式为 `http://<目标主机>:8788`。实际公网 IP 见本次部署核查的交付说明。已验证的入口使用 HTTP，直接通过公网发送令牌和输入内容时没有 TLS 加密保护。

## 运行版本与维护

- **运行代码。** 两台主机的 `typeflow_server.py` 字节一致，与仓库提交 `72979cd` 的该文件匹配。核查时 `origin/main` 为 `9ea4bec`，其中该文件已更新。单文件比对无法确定整套部署的提交版本。查阅接口和学习功能时，应区分当前运行版本和主线源码。
- **自动更新。** 台湾的 `typeflow-auto-update.timer` 已调度，但最近一次 `typeflow-auto-update.service` 以状态码 1 退出。日志出现 `ModuleNotFoundError` 并提及 `lexicon_sync`，线上部署目录也缺少 `lexicon_sync.py`。本次核查时旧版健康接口仍正常。维护时可用 `journalctl -u typeflow-auto-update.service` 核对更新失败的具体步骤。
- **流量保护。** 台湾的 `typeflow-egress-guard.timer` 定期运行部署目录中的 `egress_guard.py`。该脚本统计网卡发送字节，当日累计达到 200 MiB 或当月累计达到 800 MiB 时，会停止上述两个业务服务。若两个端口同时失联，可先检查 `typeflow-egress-guard.service` 的日志。

## 复核入口

云端可运行以下命令筛选台湾实例，并确认其状态、机型与当前外部 IP。将 `PROJECT_ID` 替换为运维项目 ID。

```bash
gcloud compute instances list --project=PROJECT_ID \
  --filter='zone:asia-east1' \
  --format='table(name,zone.basename(),status,machineType.basename(),networkInterfaces[0].accessConfigs[0].natIP)'
```

登录目标实例后，可用以下只读命令区分服务运行状态、健康响应和定时任务状态。

```bash
systemctl is-active typeflow-host.service ai-translator-relay.service
curl -fsS http://127.0.0.1:8788/health
curl -fsS http://127.0.0.1:18765/health
systemctl list-timers --all 'typeflow-*'
systemctl show typeflow-auto-update.service -p Result -p ExecMainStatus
```

主线实现可参阅 [TypeFlow 服务端](../server/typeflow_server.py)、[Windows 客户端](../windows/Core/HostClient.cs)、[iOS 客户端](../ios/Shared/HostClient.swift)和[更新协议](auto-update-protocol.md)。
