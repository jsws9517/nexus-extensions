# Publishing extensions

`nexus-extensions` is the single publishing hub for **all Nexus plugins and third-party feature support**. This document defines how a package is published so that every branch stays installable on its own.

## Two kinds of extension

| Kind | Branch pattern | Use it for | Typical package |
| --- | --- | --- | --- |
| `plugin` | `plugin/<name>` | Nexus-native tool, skill, or automation packages | `index.ts` / `SKILL.md` / `<name>.manifest.json` |
| `feature` | `feat/<name>` | Third-party feature support that Nexus integrates with | service, executable, Docker image, library, MCP server |

`main` holds only this hub: the overview, the machine-readable [`registry.json`](../registry.json), and release artifacts. It never holds an implementation's source.

## Hard rules

1. **One extension per branch.** The branch root is the package root and must be installable without any other branch.
2. **Branches are never merged** into `main` or into each other. Publishing means creating or updating the branch.
3. **Every branch has a root `README.md`** with install, run, configuration, and API details.
4. **Every branch has an `extension.json`.** The publish script generates one when it is missing.
5. **Every published branch has an entry in `registry.json`** on `main`.
6. **No secrets.** Never commit `.env`, tokens, keys, or credentials. Ship `config-example.*` instead.
7. **Large files use Git LFS.** The publish script adds rules for common binary assets.

### Naming

- Lowercase only: `^[a-z0-9][a-z0-9._-]*$`.
- Use a stable, descriptive name (`rapidocr-fastapi`, not `ocr2`).
- The branch name is the extension identity. Do not rename a published branch; publish a new extension instead.

## Package layout

### Tool plugin (`plugin/<name>`)

```text
index.ts            ToolDef + implementation
routing.ts          CJK routing keywords
<name>.test.ts      test stub
extension.json      hub metadata
README.md           install / configuration / usage
```

Generated with `nexus plugin new <name> --kind tool`.

### Skill plugin (`plugin/<name>`)

```text
SKILL.md            frontmatter (name, description, version) + instructions
extension.json
README.md
assets/             optional
```

Generated with `nexus plugin new <name> --kind skill`.

### Automation plugin (`plugin/<name>`)

```text
<name>.manifest.json
extension.json
README.md
```

Generated with `nexus plugin new <name> --kind automation`.

### Feature support (`feat/<name>`)

Whatever the runtime needs, plus:

```text
README.md           install / run / API / ports
extension.json
<runtime files>     source, requirements.txt, Dockerfile, scripts, ...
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

| Field | Values | Notes |
| --- | --- | --- |
| `name` | lowercase slug | must match the branch suffix |
| `kind` | `plugin`, `feature` | publishing line |
| `type` | `tool`, `skill`, `automation`, `service`, `executable`, `docker`, `library`, `mcp` | package form |
| `branch` | `plugin/<name>` or `feat/<name>` | full branch name |
| `summary.en` / `summary.zh` | string | short catalog text |
| `entry` | string, optional | main executable or module |
| `ports` | integer array, optional | default ports |
| `status` | `stable`, `beta`, `prototype`, `deprecated` | catalog status |

## `registry.json`

`registry.json` on `main` is the authoritative catalog. Every published branch must have one object in its `extensions` array:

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

The publish script prints a ready-to-paste object after a successful push.

## Publishing a new extension

1. Prepare the package in a dedicated directory, for example:

   ```powershell
   nexus plugin new my-tool --kind tool --desc "What it does" --keywords "关键词1,关键词2" --out D:\build\my-tool
   ```

   or assemble a feature directory with its runtime files and `README.md`.

2. Add `README.md` and, if the script will not generate it, `extension.json`.

3. From the hub root, publish the branch:

   ```powershell
   # Plugin
   pwsh .\scripts\publish.ps1 -Name my-tool -Kind plugin -Source D:\build\my-tool `
     -Type tool -Summary "What it does" -SummaryZh "它做什么" -Status beta

   # Feature support
   pwsh .\scripts\publish.ps1 -Name my-service -Kind feature -Source D:\build\my-service `
     -Type service -Ports 8010 -Summary "Local my-service" -SummaryZh "本地 my-service"
   ```

4. Add the printed object to `registry.json` on `main`, commit, and push `main`.

5. Verify the branch exists:

   ```powershell
   git ls-remote --heads origin plugin/my-tool
   git ls-remote --heads origin feat/my-service
   ```

## Updating an existing extension

Re-run the same command with `-Update`:

```powershell
pwsh .\scripts\publish.ps1 -Name my-tool -Kind plugin -Source D:\build\my-tool -Update
```

Without `-Update` the script refuses to overwrite an existing branch. Updates mirror the source directory, so files removed from the source are removed from the branch; common build artifacts are excluded automatically.

## Script behaviour

`scripts/publish.ps1`:

1. validates the name, source directory, git repo, and `origin` remote;
2. creates a temporary worktree — an orphan branch for a new extension, the existing branch tip for an update;
3. removes tracked files from that worktree, then mirrors the source package into it;
4. excludes `.git`, `node_modules`, `.venv`/`venv`/`env`, Python and JS caches, `build`, `dist`, `target`, `out`, and common log/bytecode files;
5. adds Git LFS rules for any `.exe`, `.dll`, `.onnx`, `.gguf`, `.safetensors`, `.bin`, `.pt`, `.pth`, `.zip`, or `.7z` present;
6. generates `extension.json` when the package does not provide one;
7. commits, pushes, removes the temporary worktree, and prints the registry entry.

Useful flags:

| Flag | Effect |
| --- | --- |
| `-DryRun` | print the plan and change nothing |
| `-NoPush` | create or update the local branch only |
| `-Update` | republish an existing branch |
| `-Message <text>` | override the commit message |
| `-KeepWorktree` | keep the temporary worktree for debugging |
| `-Ports 8005,8007` | record default ports |
| `-Status stable` | set catalog status (default `beta`) |

## Binaries and releases

- Git LFS handles typical executables and model files.
- GitHub rejects files larger than 100 MB even through LFS. Publish those as assets under **Releases** on `main` and link them from the branch `README.md`.
- Never commit more than one copy of a large model or runtime; reference the release asset instead.

## Security

- Do not commit credentials, `.env` files, private keys, or customer data.
- Pin dependency versions and document the download source.
- For local services, bind to `127.0.0.1` by default and document any wider exposure.
