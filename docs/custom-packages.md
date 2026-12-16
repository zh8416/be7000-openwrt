# 自定义包工作流（手动加包 → 重签进 feed → 固化进固件）

## 目标

在不改动 tag 驱动的主固件构建（`linux738.yml`）前提下，手动填第三方源里的包名，把包重签后发布到**自己的** gh-pages feed，再用 ImageBuilder 固化进 sysupgrade，保证 sysupgrade 后包不丢。全程用自己的 GitHub Actions / release / feed，不碰作者队列。

## 硬前提（决定能力边界）

- 固件 = Linux **7.3.8** 内核，ABI `4414b3b2...`，架构 `aarch64_cortex-a73`。
- 第三方发布的 `aarch64_generic` / `aarch64_cortex-a53|a72|a76` 用户态 musl 二进制与 A73 指令集兼容，可以只改 apk 的 arch 标签后重签（honk 就是这个原理）。
- **任何含 `.ko` 的包（kmod）都不能靠改标签装**：vermagic 绑内核版本。脚本会直接拒绝这类包。

由此分两层：

| 层 | 覆盖 | 触发 | 成本 |
|---|---|---|---|
| 第一层 | 纯用户态二进制 / 脚本 / LuCI / noarch | 手动填包名 | 分钟级 |
| 第二层 | 需要内核模块的包 | 改内核 config 重编 + ABI 重签 + 重出基线 | 小时级，ABI 会变 |

绝大多数 LuCI 插件、代理客户端主体、工具软件属于第一层。

## 为什么"必须固化进固件"

- feed 只是云仓库；`apk add` 装的包在 overlay 里，sysupgrade 会丢。
- 只有把包和 `/etc/apk/world` 写进固件 squashfs，才不会被升级覆盖。
- `romsync` 会在内核变化时尝试从 feed 重装用户后装的包，但依赖网络、不可靠，不能作为保证。

## 第一层：custom-package 工作流

文件：`.github/workflows/custom-package.yml` + `scripts/custom-package.py`

### 用法

Actions → “custom package feed” → Run workflow，填写：

- `sources`：每行一个源，两种形式
  - GitHub 仓库 release：`owner/repo`（取最新）或 `owner/repo@tag`（固定版本），会拉该 release 里所有 `.apk` 资产
  - apk 直链：`https://.../xxx.apk`
- `packages`（可选）：包名子串过滤，每行一个；留空=取源里所有可处理的 apk
- `feed_dir`：发布目录。默认 `extra/aarch64_cortex-a73`，已在 v1.6.9 基线源列表里，ImageBuilder 可直接识别
- `publish`：取消勾选=只构建+验签不发布（dry run），用于先验证

### 行为

1. 拉源里的 apk（GitHub API / 直链）。
2. `apk adbdump` 读元数据；解包检查：
   - 含 `.ko` → 拒绝并打印原因，不发布。
   - `aarch64_generic`/a53/a72/a76 → 改 arch 为 `aarch64_cortex-a73`；已是 a73 → 幂等重签；noarch → 保留。
3. 用仓库 secret `APK_SIGNING_KEY` 重签，保留全部文件、依赖、provides、维护脚本。
4. `apk verify` 验签，`apk mkndx` 建索引，再验索引。
5. 发布到 gh-pages `feed/<feed_dir>/`，带 5 次 push 重试。

### 已验证

- `aarch64_generic` → a73 retag + 重签 + 索引：通过（用官方 25.12 的 gzip 包 dry run）。
- 原生 a73 包幂等重签：通过。
- kmod 拒绝保护：通过（喂入 kmod-apk，明确报 `contains 1 kernel module(s) ...` 并中止）。

## 第二层：固化进固件（ImageBuilder）

1. 第一层发布后，包名出现在 `feed/<feed_dir>/`（默认 `extra/aarch64_cortex-a73`）。
2. 触发你 fork 的 `imagebuilder.yml`（已在 `93b8593d` 完成 fork 兼容化：自有 release + 自有 feed、缺包即失败不回源作者）。
3. `kit` JSON 里列出要预置的包，例如：
   ```json
   {"schema":"beam-packages-v1","device":"rc06","version":"1.6.9",
    "packages":["gzip"]}
   ```
4. `resolve.py` 的 `plan()` 只要发现包在固件源路径对应的 folder 且有 `packages.adb`，就算 `available`，直接装进 squashfs，不 POST 作者商店。
5. 产物 sysupgrade 里包和 world 写死在 ROM，sysupgrade 不丢。

注意：`resolve.py` 判定可用路径来自**基线固件的 `/etc/apk/repositories.d/`**。默认 `extra` 路径已在 v1.6.9 基线里，所以能直接识别。若改用其它 `feed_dir`，需要先把该路径加进基线固件的源列表并重出基线。

## 第二层（kmod 专项，按需）

当某包确实需要内核模块时：

1. 在 `scripts/linux738/build.sh` 里用 `scripts/config` 打开对应 `CONFIG_*=m`（参照 `CONFIG_NET_CLS_BPF=m` 那段）。
2. `modules.py` 会按新 config 重算 ABI，把 `.ko` 打成新 ABI 的 kmod apk 并签名。
3. 重出基线固件（ABI 变化 → 全量 kmod 重签）。
4. 之后 ImageBuilder 才能把依赖这些 kmod 的用户态包一起固化。

这一步会改变 ABI，是全链路里最重的部分，只在确实需要时做。

## 方案 2（备用，暂不实施）：在主 workflow 加预置参数

如果后期 ImageBuilder 路径不好用，可改为在 `linux738.yml` 的 `workflow_dispatch` 里加可选输入 `extra_packages`，在 `rootfs.sh` 阶段把这一批包通过 `fetch-preload.py` 预先下载并 `ap add` 进 squashfs。

思路要点：

- `workflow_dispatch.inputs.extra_packages`（字符串，空格/逗号分隔的包名）。
- 传给 `build.sh` → `rootfs.sh`；在 `fetch-preload.py` 的 `TARGETS` 后追加这些包（带版本约束可选），让 apk solver 算依赖闭包。
- `rootfs.sh` 里现有的离线 preload 安装机制（`ap add --no-scripts --upgrade`）直接复用，manifest 增加对应断言。
- tag push 路径不传该参数 → 行为完全不变（默认固件不含额外包）。
- 风险：动主构建脚本，和上游合并时冲突面变大；ABI/依赖不满足时整包构建失败。故列为备用。

## 边界与注意

- 不碰 `build.yml`（长期约束）。
- tag 发布主流程默认不含任何额外包。
- 不占用作者的按需编译队列。
- retag 只对指令集兼容的 aarch64 用户态二进制成立；带 `.ko`、带 x86 二进制、带硬版本依赖冲突的包需要个别处理。
