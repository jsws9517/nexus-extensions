# 发布扩展

`nexus-extensions` 是**所有 Nexus 插件与三方 feat 支持**的唯一发布地。本文规定发布方式，确保每个分支都能独立安装、运行。

## 两类扩展

| 类型 | 分支命名 | 适用场景 | 典型内容 |
| --- | --- | --- | --- |
| `plugin` | `plugin/<name>` | Nexus 原生插件：tool / skill / automation | `index.ts` / `SKILL.md` / `<name>.manifest.json` |
| `feature` | `feat/<name>` | Nexus 集成的三方能力支持 | 服务、可执行文件、Docker 镜像、库、MCP Server |

`main` 只保留总览、机器可读的 [`registry.json`](../registry.json) 和发布物，不放任何实现的源码。

## 硬性规则

1. **一个分支一套扩展。** 分支根目录就是包根目录，不依赖其他分支即可安装。
2. **分支之间不合并**，也不合并进 `main`。发布 = 新建或更新分支。
3. **每个分支根目录必须有 `README.md`**，写清安装、启动、配置和 API。
4. **每个分支必须有 `extension.json`**；发布脚本会在缺失时自动生成。
5. **每个已发布分支必须在 `main` 的 `registry.json` 中登记。**
6. **禁止提交密钥。** 不要提交 `.env`、Token、私钥或客户数据；用 `config-example.*` 代替。
7. **大文件走 Git LFS。** 发布脚本会自动为常见二进制格式追加规则。

### 命名

- 只允许小写：`^[a-z0-9][a-z0-9._-]*$`。
- 名字要稳定、可描述（如 `rapidocr-fastapi`，不要用 `ocr2`）。
- 分支名就是扩展标识。已发布的分支不要改名；需要改名时按新扩展发布。

## 包结构

### Tool 插件（`plugin/<name>`）

```text
index.ts            ToolDef 与实现
routing.ts          中文路由关键词
<name>.test.ts      测试桩
extension.json      发布元数据
README.md           安装 / 配置 / 使用
```

由 `nexus plugin new <name> --kind tool` 生成。

### Skill 插件（`plugin/<name>`）

```text
SKILL.md            frontmatter（name、description、version）+ 指令正文
extension.json
README.md
assets/             可选
```

由 `nexus plugin new <name> --kind skill` 生成。

### Automation 插件（`plugin/<name>`）

```text
<name>.manifest.json
extension.json
README.md
```

由 `nexus plugin new <name> --kind automation` 生成。

### 三方 feat 支持（`feat/<name>`）

运行时需要的文件，外加：

```text
README.md           安装 / 启动 / API / 端口
extension.json
<runtime files>     源码、requirements.txt、Dockerfile、脚本等
```

## `extension.json`

```json
{
  "name": "my-service",
  "kind": "feature",
  "type": "service",
  "branch": "feat/my-service",
  "summary": {
    "en": "One-line English summary.",
    "zh": "一行中文说明。"
  },
  "entry": "server.py",
  "ports": [8010],
  "status": "beta"
}
```

| 字段 | 取值 | 说明 |
| --- | --- | --- |
| `name` | 小写 slug | 必须与分支后缀一致 |
| `kind` | `plugin`、`feature` | 发布类型 |
| `type` | `tool`、`skill`、`automation`、`service`、`executable`、`docker`、`library`、`mcp` | 包形态 |
| `branch` | `plugin/<name>` 或 `feat/<name>` | 完整分支名 |
| `summary.en` / `summary.zh` | 字符串 | 目录简介 |
| `entry` | 字符串，可选 | 主入口文件或模块 |
| `ports` | 整数数组，可选 | 默认端口 |
| `status` | `stable`、`beta`、`prototype`、`deprecated` | 目录状态 |

## `registry.json`

`main` 上的 `registry.json` 是权威目录。每个已发布分支都要在 `extensions` 数组中有一个对象：

```json
{
  "name": "my-service",
  "kind": "feature",
  "type": "service",
  "branch": "feat/my-service",
  "summary": {
    "en": "One-line English summary.",
    "zh": "一行中文说明。"
  },
  "ports": [8010],
  "status": "beta"
}
```

发布脚本成功推送后会打印可直接粘贴的对象。

## 发布新扩展

1. 在独立目录准备包，例如：

   ```powershell
   nexus plugin new my-tool --kind tool --desc "What it does" --keywords "关键词1,关键词2" --out D:\build\my-tool
   ```

   或准备一个包含运行时文件和 `README.md` 的三方 feat 目录。

2. 补上 `README.md`；如果不用脚本生成，再补 `extension.json`。

3. 在仓库根目录发布分支：

   ```powershell
   # 插件
   pwsh .\scripts\publish.ps1 -Name my-tool -Kind plugin -Source D:\build\my-tool `
     -Type tool -Summary "What it does" -SummaryZh "它做什么" -Status beta

   # 三方 feat 支持
   pwsh .\scripts\publish.ps1 -Name my-service -Kind feature -Source D:\build\my-service `
     -Type service -Ports 8010 -Summary "Local my-service" -SummaryZh "本地 my-service"
   ```

4. 把打印出的对象加入 `main` 的 `registry.json`，提交并推送 `main`。

5. 确认分支已存在：

   ```powershell
   git ls-remote --heads origin plugin/my-tool
   git ls-remote --heads origin feat/my-service
   ```

## 更新已有扩展

在同一条命令上加 `-Update`：

```powershell
pwsh .\scripts\publish.ps1 -Name my-tool -Kind plugin -Source D:\build\my-tool -Update
```

不加 `-Update` 时脚本拒绝覆盖已有分支。更新会镜像源目录：源里删掉的文件会从分支删除；常见构建产物自动排除。

## 脚本行为

`scripts/publish.ps1` 会：

1. 校验名称、源目录、git 仓库和 `origin` 远程；
2. 创建临时 worktree：新扩展用 orphan 分支，更新用已有分支顶端；
3. 清空该 worktree 的已跟踪文件，再把源包镜像进去；
4. 排除 `.git`、`node_modules`、`.venv`/`venv`/`env`、Python/JS 缓存、`build`、`dist`、`target`、`out` 以及常见日志/字节码；
5. 为实际存在的 `.exe`、`.dll`、`.onnx`、`.gguf`、`.safetensors`、`.bin`、`.pt`、`.pth`、`.zip`、`.7z` 追加 Git LFS 规则；
6. 包内没有 `extension.json` 时自动生成；
7. 提交、推送、删除临时 worktree，并打印 registry 条目。

常用参数：

| 参数 | 作用 |
| --- | --- |
| `-DryRun` | 只打印计划，不做任何改动 |
| `-NoPush` | 只创建或更新本地分支 |
| `-Update` | 重新发布已有分支 |
| `-Message <text>` | 自定义提交信息 |
| `-KeepWorktree` | 保留临时 worktree 便于排查 |
| `-Ports 8005,8007` | 记录默认端口 |
| `-Status stable` | 设置目录状态（默认 `beta`） |

## 二进制与 Release

- Git LFS 负责常见可执行文件和模型文件。
- GitHub 对单文件有 100 MB 硬限制，即使走 LFS 也不行。超大文件放在 `main` 的 **Releases** 资源中，并在分支 `README.md` 里链接。
- 不要在仓库里重复提交同一份大模型或运行时，引用 Release 资源即可。

## 安全

- 不提交凭据、`.env`、私钥或客户数据。
- 固定依赖版本，并注明下载来源。
- 本地服务默认只绑定 `127.0.0.1`，如需对外暴露必须在 README 中说明。
