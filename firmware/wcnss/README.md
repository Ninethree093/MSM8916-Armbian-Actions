# WCNSS 固件（WiFi/BT）

来源：`Debian13_K6.19.0-rc6-20260310.zip` 的 rootfs，即社区为这批设备做的
可用镜像。这些是 Qualcomm 的二进制固件，随设备分发，无法从源码构建。

| 文件 | 作用 |
| --- | --- |
| `wcnss.mdt` + `wcnss.b00/.b01/.b02/.b04/.b06/.b09/.b10/.b11` | WCNSS 协处理器固件，由 `qcom_wcnss_pil` 加载 |
| `wlan_nv/WCNSS_qcom_wlan_nv.bin` | WiFi 校准数据 |

⚠️ **`WCNSS_qcom_wlan_nv.bin` 是每台设备专属的校准数据**，来自设备自己的
`persist` 分区。仓库里这份是通用样本，能开机但射频指标未必最优。

想换成自己设备的：
1. 用 9008 备份出 `persist.img`
2. 用 7-Zip 打开，取出 `WCNSS_qcom_wlan_nv.bin`
3. 覆盖镜像里的 `/lib/firmware/wlan/prima/WCNSS_qcom_wlan_nv.bin`

（社区那份包的 readme 里也写了同样的步骤。）
