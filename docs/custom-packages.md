# 自定义包工作流（只填包名 → feed + 含包固件）

## 目标

不改动 tag 驱动的主固件构建（`linux738.yml` / `build.yml`），日常只需要填**包名**，由预置源配置自动完成：

1. 拉包 → 判架构 → 重签 → 发布到**自己的** gh-pages feed；
2. 生成 kit → 用 ImageBuilder 把包**固化进 squashfs** → 产出 sysupgrade artifact。

全程用自己 fork 的 Actions / release / feed，不碰作者的按需编译队列。

## 先理清三个概念（很重要）

| 东西 | 性质 | 说明 |
|---|---|---|
| feed 里的 apk | 云仓库，持久 | 放 gh-pages，不删就在 |
| 刷入路由器的固件 | 整体替换 ROM | sysupgrade 用新镜像整体覆盖，不是增量升级 |
| 固化进固件的包 | 属于该固件的一部分 | **不参与在线升级**（在只读 squashfs 里），要换只能重出一个固件 |

结论：定制包既然固化进固件，就**不存在“升级后丢失”的问题**——它本来就在新固件里；也不存在“在线升级”——变版本 = 重新生成一个含新版包的固件。所以这套工作流定位为**一次性、跑完即结束**，不承诺跨版本复用。

## 硬前提（决定能力边界）

- 固件架构 `aarch64_cortex-a73`，内核与 ABI 必须匹配 7.3.8 基线。
- 第三方 `aarch64_generic` / a53 / a72 / a76 的用户态 musl 二进制与 A73 指令集兼容，只改 apk 的 arch 标签 + 重签即可（honk 就是这个原理）。
- **任何含 `.ko` 的 kmod 都不能靠改标签装**：vermagic 绑死内核。`scripts/custom-package.py` 会直接拒绝。
- 用户态包的依赖由 ImageBuilder 里的 apk solver 从自有 feed 自动解析；缺包会明确报错（fork 已改造为不回源作者商店）。
- 当前链路消费的是**成品 apk / Release 资产**，不是 OpenWrt 源码层的 `src-git`。真正的 `src-git` 源码编译属于另一个“第二层”流程。

## 预置源映射（本次新增）

配置文件：`config/custom-sources.json`

默认 profile：

- `default`：使用锁版本的第三方 Release 源，并按基线 manifest 做“基础源优先”。
- `none`：只允许基线里已有的包，不允许引入第三方包。

当前 `default` 预置的仓库源是 `kenzok8/small@92-x86_64-25.12.0`。这是一条**源级映射**，不是针对某个包名做特化。

### 名称冲突规则（基础源优先）

`scripts/custom-source-map.py` 会读取基线包清单 `openwrt-qualcommbe-ipq95xx-xiaomi_be7000.manifest`，按以下顺序决策：

1. **包在基线 manifest 里，且没有显式覆盖** → 保持基础源，不重新拉、不重签、不进 `extra` feed。
2. **包在基线 manifest 里，但映射里写了 `override_base: true`** → 用指定第三方源覆盖，并在日志里打印 `base overridden`。
3. **包不在基线 manifest 里** → 用 profile 的默认源，或该包的显式 `source` / `url`。
4. **手工填了 `sources_override`** → 视为明确要绕过预置映射，基础源优先逻辑关闭。
5. **请求了精确包名但源里找不到对应 apk** → feed job 直接失败，不静默生成空 feed。

这样第三方 `luci-app-*` 与基础/官方源同名时，不会被 apk solver 靠 feed 顺序“随便挑一个”。

### 怎么新增一个常用源

只改 `config/custom-sources.json`，不用改工作流：

```json
{
  "version": 1,
  "profiles": {
    "default": {
      "base_manifest": "openwrt-qualcommbe-ipq95xx-xiaomi_be7000.manifest",
      "repos": [
        "owner/repo@locked-tag"
      ],
      "urls": [],
      "packages": {
        "some-package": {
          "source": "owner/another-repo@locked-tag",
          "override_base": false
        }
      }
    }
  }
}
```

字段说明：

- `repos`：profile 默认源。`owner/repo@tag` 表示锁定 Release；只写 `owner/repo` 表示取 latest，不推荐长期使用。
- `urls`：apk 直链，通常带版本号，天然锁版本。
- `packages`：可选的包级精确映射。一个包只能写一个 `source` 或 `url`。
- `override_base`：只有设为 `true` 时才允许覆盖基线里已有的同名包。

## 主用工作流：`.github/workflows/custom-firmware.yml`

一条龙，**推荐日常只用这个**。

Run workflow 平时只填一个参数：

- `packages`：要固化进固件的包名（apk 的精确 name，如 `honk`）。多个用空格或逗号分隔，也兼容换行和分号；GitHub 表单是单行输入框，建议用逗号或空格。

高级参数：

- `source_profile`：默认 `default`；需要只跑基线包时选 `none`。
- `sources_override`：临时手工源，多个用空格或逗号分隔，每条为 `owner/repo[@tag]` 或 `https://.../xxx.apk`；会覆盖预置映射与基础源优先。
- `publish_feed`：默认 true（先发 feed 再出固件）。

两个 job 自动串联：

1. **feed job**：解析包名 → 拉包 → 按包名精确筛选 → 去重（多架构 release 只取最接近 a73 的一个）→ retag → 用自己的密钥重签 → 保留原有 feed 包 → 重建索引 → 发布到 `feed/extra/aarch64_cortex-a73/`。
2. **firmware job**：按 `packages` 生成 kit JSON → `resolve.py` 解析依赖 → `build.sh` 把包装进 squashfs → 上传 `*-sysupgrade.bin` artifact（保留 3 天）。

已验证的历史 run `49741420165`：官方 25.12 的 `htop`（generic）retag 成 a73 → 发 feed（4 个原有包全部保留）→ ImageBuilder 自动装 `htop 3.5.3-r1` → 出 `beam-rc06-1.6.9-custom-*.bin`，SHA 校验全过。

## 辅助工作流：`.github/workflows/custom-package.yml`

只做第一半（解析源 / 拉包 / 重签 / 发 feed），**不**出固件。适合只想先把包放进 feed、之后再单独触发 ImageBuilder 的场景。

参数与主工作流一致，多一个 `publish=false` 可 dry-run（只构建验签不发布）。

## 源码编译工作流：`.github/workflows/source-build.yml`（无成品 apk 时用）

当第三方只有源码（如 `kenzok8/small-package` 这种 src-git 仓库）、没有可拉的成品 apk release 时，用这条。表单只填两样：

- `repo_url`：源码仓库 URL，`https://github.com/owner/repo` 或 `.git` 结尾均可。
- `packages`：要编译的包名（Makefile 里的 `PKG_NAME`），多个用空格/逗号分隔。

高级参数：`repo_ref` 锁提交/tag（强烈建议填，便于复现）；`feed_name` 一般不动；`publish` 取消勾选可 dry-run。

流程：复用 `build.yml` 的 openwrt `d958caf` 源码树与移植补丁 → 把你的仓库作为 `src-git` feed 加入 → `scripts/feeds install` 目标包 → `make package/<包名>/compile` → 用自有密钥验签/重签/建索引 → 发到 `feed/extra/aarch64_cortex-a73/`。之后可用 `custom firmware` 把包固化进固件。

要点：

- **为什么能用 6.18 源码树给 7.3.8 固件编包**：用户态包（LuCI/代理客户端/工具）不绑内核 ABI，只要架构是 `aarch64_cortex-a73`、musl 兼容即可，与 7.3.8 内核线解耦。
- **依赖**：由 OpenWrt 构建系统按 Makefile 解析；`kmod-*` 依赖由基线 feed 提供，本工作流**拒绝**把编译出的 `.ko` 发进用户态 feed（kmod 必须回 7.3.8 内核树编，见下节）。
- **耗时**：首次要编 toolchain，可能 1–3 小时；后续 Actions 缓存命中会快很多。
- 编译底座锁定在 `patches/port/BASE` 的 commit，与固件发布源同源。

## 关于版本变化

预置源默认写死 `@tag`，所以同一份配置每次跑都会拉到同一版本。想升级第三方包时，改 `config/custom-sources.json` 里的 tag 或 apk 直链再跑，得到的是一个**全新的一次性固件**，不会“在线升级”旧包。

`source_profile=none` 时只允许基线包；如果填了基线里没有的包，会明确失败。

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
- 当前默认是单一预置源；后续若加多个源，需注意源间同名包，建议用 `packages` 做精确映射而不是依赖 feed 顺序。
