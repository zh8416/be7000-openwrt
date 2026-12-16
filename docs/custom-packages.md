# 自定义包工作流（填源+包名 → feed + 含包固件）

## 目标

不改动 tag 驱动的主固件构建（`linux738.yml` / `build.yml`），手动填第三方源地址和包名，一条龙完成：

1. 拉包 → 判架构 → 重签 → 发布到**自己的** gh-pages feed；
2. 生成 kit → 用 ImageBuilder 把包**固化进 squashfs** → 产出 sysupgrade artifact。

全程用自己 fork 的 Actions / release / feed，不碰作者的按需编译队列。

## 先理清三个概念（很重要）

| 东西 | 性质 | 说明 |
|---|---|---|
| feed 里的 apk | 云仓库，持久 | 放 gh-pages，不删就在 |
| 刷入路由器的固件 | 整体替换 ROM | sysupgrade 用新镜像整体覆盖，不是增量升级 |
| 固化进固件的包 | 属于该固件的一部分 | **不参与在线升级**（在只读 squashfs 里），要换只能重出一个固件 |

结论：定制包既然固化进固件，就**不存在"升级后丢失"的问题**——它本来就在新固件里；也不存在"在线升级"——变版本 = 重新生成一个含新版包的固件。所以这套工作流定位为**一次性、跑完即结束**，不承诺跨版本复用。

## 硬前提（决定能力边界）

- 固件 = Linux **7.3.8** 内核，ABI `4414b3b2...`，架构 `aarch64_cortex-a73`。
- 第三方 `aarch64_generic` / a53 / a72 / a76 的用户态 musl 二进制与 A73 指令集兼容，只改 apk 的 arch 标签 + 重签即可（honk 就是这个原理）。
- **任何含 `.ko` 的 kmod 都不能靠改标签装**：vermagic 绑死内核。`scripts/custom-package.py` 会直接拒绝。
- 用户态包的依赖由 ImageBuilder 里的 apk solver 从自有 feed 自动解析；缺包会明确报错（fork 已改造为不回源作者商店）。

## 主用工作流：`.github/workflows/custom-firmware.yml`

一条龙，**推荐日常只用这个**。

Run workflow 填三个参数：

- `sources`：每行一个源
  - `owner/repo`（取最新 release）或 `owner/repo@tag`（锁版本）—— 拉该 release 里所有 `.apk`
  - `https://.../xxx.apk` —— apk 直链（URL 带版本号，天然锁版本）
- `packages`：要固化进固件的包名，每行一个（apk 的 name，如 `gzip`）
- `publish_feed`：默认 true（先发 feed 再出固件）

两个 job 自动串联：

1. **feed job**：`custom-package.py` 按包名去重（多架构 release 只取最接近 a73 的一个）、retag、用自己的密钥重签、保留原有 feed 包、重建索引 → 发布到 `feed/extra/aarch64_cortex-a73/`。
2. **firmware job**：按 `packages` 生成 kit JSON → `resolve.py` 解析依赖 → `build.sh` 把包装进 squashfs → 上传 `*-sysupgrade.bin` artifact（保留 3 天）。

已验证（run `49741420165`）：官方 25.12 的 `htop`（generic）retag 成 a73 → 发 feed（4 个原有包全部保留）→ ImageBuilder 自动装 `htop 3.5.3-r1` → 出 `beam-rc06-1.6.9-custom-*.bin`，SHA 校验全过。

## 辅助工作流：`.github/workflows/custom-package.yml`

只做第一半（拉包/重签/发 feed），**不**出固件。适合只想先把包放进 feed、之后再单独触发 ImageBuilder 的场景。参数同上，多一个 `publish=false` 可 dry-run（只构建验签不发布）。

## 关于版本变化

同一个 `owner/repo` 源，不写 `@tag` 时每次取 latest release，上游版本变了就会拉到新版本；写 `@tag` 或 apk 直链则锁定版本。无论哪种，每次跑都是出一个**全新的一次性固件**，不会因为"升级"而保留旧包——这正是定制包应有的行为。

## kmod 怎么办（第二层，按需）

v1.6.9 内核 config 已编为模块：`CONFIG_TUN` / `INET_DIAG` / `DUMMY` / `NFT_TPROXY` / `NET_CLS_BPF`；未编：`NFT_SOCKET` / `NETFILTER_TPROXY`。

若某包确实需要新 kmod：

1. 在 `scripts/linux738/build.sh` 里用 `scripts/config` 打开对应 `CONFIG_*=m`（参照 `CONFIG_NET_CLS_BPF=m` 段）。
2. `modules.py` 按新 config 重算 ABI，把 `.ko` 打成新 ABI 的 kmod apk 并签名。
3. 重出基线固件（ABI 变化 → 全量 kmod 重签），之后 ImageBuilder 才能带依赖这些 kmod 的包。

这是全链路最重的部分，只在确实需要时做；普通 LuCI 插件、工具软件、代理客户端主体都走不到这一步。

## 边界与注意

- 不碰 `build.yml`（长期约束）；tag 发布主流程默认不含任何额外包。
- 不占用作者的按需编译队列。
- retag 只对指令集兼容的 aarch64 用户态二进制成立；带 `.ko`、x86/arm 二进制会被拒绝或跳过。
- feed 发布用 contents API 拉取现存包（曾因 raw CDN 缓存延迟导致旧包被误删，已修）；若拉取到 0 个现存包会**拒绝重建索引**，防止清空 feed。
