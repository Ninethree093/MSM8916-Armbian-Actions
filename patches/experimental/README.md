# 未启用的内核补丁（备查，不参与编译）

这里的 `*.patch` **不会被构建取用** —— `build-kernel.sh` 只遍历 `patches/` 这一层
（`$REPO/patches/*.patch`），子目录不在通配范围内。要启用就把文件移到上一级。

## 来历

2026-12-05 排查「热点下行 0.21Mbps、上行测不到」时，参考
`Ninethree093/MSM8916-ImmortalWrt-Actions`（分支 `immortalwrt`）里的
`scripts/msm89xx/package/kernel/mac80211/patches/ath/`，那组 wcn36xx 补丁共 4 个：

| 上游文件 | 本项目 | 作用 |
| --- | --- | --- |
| `93-wcn36xx-disable-ps-when-ap-active.patch` | `0002-wcn36xx-disable-ps-on-ap.patch` | 删掉 `ieee80211_hw_set(wcn->hw, SUPPORTS_PS)` |
| `92-wcn36xx-ap-group-key-swcrypto.patch` | `0003-wcn36xx-ap-group-key-swcrypto.patch` | AP 的组密钥不下发固件，返回 `-EOPNOTSUPP` 让 mac80211 走软加密 |
| `90-wcn36xx-sessionized-concurrency-basics.patch` | 未收录 | STA+AP 并发时的多播过滤隔离 |
| `94-wcn36xx-sta-ap-concurrency.patch` | 未收录 | 声明 STA+AP 接口组合（max_interfaces=2） |

90/94 是为「同一个 wlan0 既连上游 WiFi 又开热点」的并发场景准备的，本镜像
要么纯 AP、要么纯 STA（`wifi-mode`），用不上。

## 为什么没启用

- **0002**：`SUPPORTS_PS` 是 wiphy 的能力位。删掉后 `iw dev wlan0 get power_save`
  会显示 off，但 **AP beacon 里给客户端看的省电位不受它控制**（那个由 hostapd 的
  capability 决定）。我们遇到的 0.2Mbps 根因是手机侧 U-APSD，已用
  `uapsd_advertisement_enabled=0` 解决并实测到 24~59Mbps，所以这个补丁属于
  「可能有用但无证据、且会让 STA 模式失去省电」的改动。
- **0003**：风险明确 —— 组密钥走软加密后，如果 wcn36xx 的 RX 路径把帧标记为
  `RX_FLAG_DECRYPTED`（固件已解），而 key 又不在硬件里，客户端发来的广播帧
  （DHCP 请求就是广播）可能解不开，等于热点直接废掉。上游是配合 90/94 一起用的，
  我们没有对应改动，不宜单独引入。

## 如果要验证 0002

```sh
git mv patches/experimental/0002-wcn36xx-disable-ps-on-ap.patch patches/
```

然后在 `scripts/build-kernel.sh` 的 r8152 断言后面加一条：

```sh
WCN_SRC=drivers/net/wireless/ath/wcn36xx/main.c
if grep -q 'ieee80211_hw_set(wcn->hw, SUPPORTS_PS)' "$WCN_SRC"; then
  echo "::error::0002 没打上：wcn36xx 仍在宣告 SUPPORTS_PS"; exit 1
fi
```

刷机后对比三点：`iw dev wlan0 get power_save` 是否变 `off`、手机熄屏测速是否
仍稳定在 24Mbps+、以及 `wifi-mode client` 连路由器时是否还能正常上网
（STA 模式会失去 PS，USB 供电下不影响使用）。

补丁已按 6.18 的源码核对过上下文（`SUPPORTS_PS` 在 `main.c:1429`，
`case SET_KEY:` 的 `} else {` 在 575 行，`case DISABLE_KEY:` 在 598 行，
`out:` 标签在 623 行），可以直接 `patch -p1` 应用。
