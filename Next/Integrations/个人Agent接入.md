# 把声迹的一场会议交给个人 Agent

打开会议，在侧栏选择「个人 Agent 授权」。填入助理名称，例如 Muse。勾选可读取的内容并生成 Key。每个助理使用自己的 Key，可在同一个窗口单独撤销。生成后可复制 Key 或包含 Key 的 MCP 配置，请将它们保存在助理的私密配置中。

## 本机 MCP 客户端

点击「复制本机 MCP 配置」，粘贴到支持 stdio 的客户端配置中。支持单独填写命令的客户端可从配置中取出 command、args 和 env。应用移动后需更新 command 路径。客户端会启动随应用提供的只读程序，声迹窗口可以关闭。

Agent 可发现已授权的 `read_transcript`、`read_minutes` 和 `read_mindmap`。例如，向 Agent 说“根据这场会议的决定制作一页汇报，将支持这些决定的发言时间列在页脚”。文件生成能力由该 Agent 提供。

## 支持 HTTP 或自定义工具的助理

在授权面板启用本机 HTTP，保持声迹运行。可导入同目录的 `voicetrace.openapi.json`，认证方式选择 HTTP Bearer，把会议 Key 填入密钥栏。也可在自定义工具中直接配置 GET 请求。将 Key 作为环境变量 `VOICETRACE_KEY` 保存在客户端后，可以这样读取纪要：

```sh
curl --fail-with-body --silent --show-error \
  -H "Authorization: Bearer $VOICETRACE_KEY" \
  http://127.0.0.1:48327/v1/meeting/minutes
```

| 路径 | 返回 |
| --- | --- |
| /v1/meeting/transcript | 发言人、段落 ID、正文，音频逐字稿另含起止秒数。每次最多 100 段，使用 next_offset 续读，null 表示结束 |
| /v1/meeting/minutes | 标题、要点、章节和来源段落 ID |
| /v1/meeting/mindmap | 节点、连线、关系名称及来源段落 ID，可重新绘图 |

Key 决定会议范围，客户端无需填写会议 ID。读取的是最新保存的内容。纪要与观点图的 status 为 idle 或 working 时，可稍后再读。stale 表示原文已更新，failed 表示最近一次整理失败，已保存的成果仍可返回。笔记、音频、问答记录和模型服务密钥均不在接口响应中。

**云端 Bot** 需要你控制的 HTTPS 网关把这些路径转发到本机回环服务，并转发 Authorization 请求头。将 OpenAPI 的 servers 地址换成网关地址。本机地址仅供同一台 Mac 使用。能否直接接入 Muse、Today AI、Duet 或 Grok Bot，取决于具体产品和运行方式是否开放 MCP、HTTP 工具或自定义连接器。

**撤销** 从下一次调用起生效，Agent 已保存的副本或生成的文件仍由该 Agent 管理。授权范围适用于通过此接口的访问。本机程序若另有操作系统文件权限，应按其本身的权限管理。
