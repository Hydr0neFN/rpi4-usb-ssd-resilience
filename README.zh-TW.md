[English](README.md) · **繁體中文**

# 在 Raspberry Pi 4 上跟一顆接觸不良的 USB SSD 共存

探針主機只要桌子被晃一下就會當機。這篇說明真正的原因，還有在驗證解法時抓到的三個 bug——其中兩個會讓機器直接死透，而且遠端救不回來。

硬體：RPi 4、DietPi on Debian 13，外接 USB SSD 的橋接晶片是 **Realtek RTL9210B-CG**（`0bda:9210`），root 檔案系統就放在那顆 SSD 上。

## 一目了然

| | |
|---|---|
| 問題 | USB 接頭瞬斷一次，整台主機就跟著倒，掉的不只是掛載點。 |
| 做了什麼 | USB 強化設定、udev 觸發的復原階梯、斷線監看，加上每日摘要。 |
| 結果 | 17 次自動復原、0 次失敗。真實斷線後 22 秒回到服務。外接盒重新插好後 9 h 43 min 內 0 次斷線。 |
| 技術棧 | RPi 4、DietPi on Debian 13、systemd、udev、bash、ext4、smartmontools、RTL9210B-CG（`0bda:9210`）。 |
| 狀態 | 使用中。最後一次事故記錄是 2026-09-15。 |

## 運作方式

```
  udev: add|bind|change             ssd-recover.timer every 60 s
  on 0bda:9210                                |
        \                                     |
         +--------------+---------------------+
                        v
                 ssd-recover.sh  (flock -n)
                        |
        +---------------+----------------+
        |                                |
   1 already mounted, writable       2 stale mount -> umount -l
        |                                |
        +---------------+----------------+
                        v
   3 up to 4x: rescan -> authorized toggle -> driver rebind
   4 mount, write test; e2fsck -p only if that fails
   5 re-bind data mounts, restart dependents
                        |
                        v
              /var/lib/ssd-recover.log  (SD card)

  ssd-linkwatch.sh -> drop rate -> alert
  ssd-report.sh    -> on-demand + daily digest
  heartbeat.sh     -> off-box ping; silence is the alert
```

root 放在 SD 卡上；SSD 降級成 `nofail` 資料掛載點，掉線只會少一個掛載，不會拖垮 kernel。橋接器一列舉，udev 規則就觸發，另有 60 秒 timer 兜底。每次復原都先檢查，再一步一步升級處理。log 都寫在 SD 卡上，被診斷的硬碟消失也還留著證據。

## 哪裡出了問題

只有第一項是顯而易見的。

**1. root 放在可插拔的磁碟上。** USB 接頭瞬斷，代價應該只是一個掛載點，不該是整個 kernel。root 在 SSD 上，每一次閃斷都致命。

**2. 外接盒直接綁在 UAS 上。** 路徑是 `/sys/bus/usb/drivers/uas/2-1:1.0`，而且哪裡都沒設 quirk。RPi 4 + RTL9210 + UAS 是出了名會卡的組合。

**3. 每次開機 USB3 link power management 都協商失敗：**

```
usb 2-1: enable of device-initiated U1 failed
```

LPM 協商失敗是假性斷線的常見來源，而且很容易漏掉——因為裝置看起來還是能用。

**4. 完全沒有證據，而且是結構性的問題。** persistent journal 從 **SSD 上**的目錄 bind mount 過來，`/var/log` 又是 50 MB 的 tmpfs（DietPi ramlog）。磁碟一掉，記錄它掉線的那份 log 也跟著消失。`journalctl --list-boots` 只剩一次開機。當機當了好幾個月，連一筆鑑識資料都沒留下。

> 追查偶發性儲存問題時，**先確認 log 寫在哪裡**。這件事沒搞定之前，其他動作都只是猜。

## 解法

**角色對調。** root 回到 SD 卡；SSD 降級成 `nofail` 資料掛載點。

```
# /etc/fstab
PARTUUID=<ssd>  /mnt/ssd  ext4  nofail,noatime,x-systemd.device-timeout=10,x-systemd.mount-timeout=20  0 0
/mnt/ssd/var/lib/<app>  /var/lib/<app>  none  bind,nofail,x-systemd.requires=/mnt/ssd  0 0
```

另外在用到資料的服務上加 `RequiresMountsFor=`，避免它在空掛載點上啟動，默默把自己的狀態寫壞。

kernel quirk（`IGNORE_UAS`、`NO_LPM`、`autosuspend=-1`）、udev 的 SCSI timeout 規則、確認訊息，以及代價（循序讀取約 153 MB/s）都放在[復原設計與背後的 bug](docs/recovery.zh-TW.md)。

> **順序很重要。** USB quirk 一定要等 root 離開 SSD 之後再套用。萬一 bulk-only transport 弄壞你的橋接器，而 root 還在上面，機器就開不起來——而你人可能不在現場。

## 實測抓到三個 bug

這些問題要真的把硬碟拔掉才會出現。在 bus 層模擬就夠：unbind／rebind 裝置，指令和完整的 udev 規則在[復原設計與背後的 bug](docs/recovery.zh-TW.md)。

**Bug 1——橋接器不會自己回來。** rebind 之後它會重新列舉，然後**區塊裝置永遠不出現**；dmesg 一直卡在 `usb 2-1: reset SuperSpeed USB device number 2 using xhci_hcd`。對 SCSI host 做 rescan **沒用**。每次都能一發救回來的是：

```
echo 0 > /sys/bus/usb/devices/2-1/authorized
sleep 4
echo 1 > /sys/bus/usb/devices/2-1/authorized
```

取消授權會逼系統做一次真正的重新列舉，跳出卡在半初始化的 reset 迴圈。這是這份文件裡最有用的一招。

**Bug 2——udev 規則永遠等不到觸發。** 最直覺的觸發條件是 `sda1`，但 `sda1` 正是復原要**生出來**的東西：規則永遠在等它自己該產生的目標。觸發條件改綁 USB 橋接器，而且 `add` 之外也要匹配 `bind`，因為 driver 層 rebind 送出的事件是 `bind`。

**Bug 3——systemd 的啟動速率限制，偏偏在最需要的時候扯後腿。** 預設 10 秒內最多 5 次。接頭一直抖，一下就超過上限，systemd 接著**拒絕**啟動復原 unit。解法是 `StartLimitIntervalSec=0`，再在腳本裡拿 `flock -n`，讓重疊的觸發自己讓路。

### 復原階梯

[`scripts/ssd-recover.sh`](scripts/ssd-recover.sh)，由 udev 觸發，另有 60 秒 backstop timer：

1. 快速路徑——已經掛載且可寫，直接結束。
2. 掛載點還卡著、裝置已經不見 → 先停掉唯一握著 handle 的服務，再 `umount -l`。**不要**用 `fuser -k -m`，那會把 Docker 和其他東西一起帶走。
3. 最多 4 輪：SCSI rescan → `authorized` toggle → `usb-storage` unbind/rebind。
4. 掛載後**確認沒有變成唯讀**，並跑一次寫入測試。只有這步失敗才跑 `e2fsck -p`；回傳 ≥ 2 就拒絕掛載並發警報。
5. 重新 bind 資料掛載點，重啟相依服務。

實測、全程無人介入的一次真實斷線：22 秒。斷線期間作業系統完全沒停：root 可寫，Docker、Home Assistant、Tailscale、SSH 和探針都還站著。

## 問題其實在實體層

兩週後同一台主機又開始掉硬碟——root 在 SD 卡上、所有 quirk 都確認生效、硬碟完全閒置。警報寫著「I/O error delta 12」。能定案的特徵在 `dmesg`：

```
usb 2-1: USB disconnect, device number 6
usb 2-1: new SuperSpeed USB device number 7 using xhci_hcd   <- 0.3 s later
```

**先 disconnect、接著重新列舉**不是 command timeout，也不是 UAS，更不是 link-power-management 失敗。實體路徑上的某個環節——接頭、線材或橋接器本身——真的把連結弄斷了。kernel 參數救不了。

**SMART 可以直接告訴你是哪一種故障，不用花錢。** 屬性 `12 Power_Cycle_Count` 和 `192 Power-Off_Retract_Count` 只有在硬碟真的斷電時才會增加：

```
smartctl -A -d sat /dev/sda | awk '$1==12||$1==192||$1==194'
```

十次斷線中，這兩個計數器**完全沒動**；同一天晚上兩次刻意拔掉實體線，`Power_Cycle_Count` 從 **2867 → 2869**。這些斷線從頭到尾都沒讓硬碟斷電。結論：SuperSpeed 訊號完整性，供電軌可以排除。真正該升級的手段是 USB 2.0 port（480 Mb/s 取代 5 Gb/s，用 ~150 MB/s 換 ~40 MB/s；在這裡，每週一次 20 GB 備份從 3 分鐘變成 10 分鐘）。

把外接盒換到同一台主機的另一個 USB3 port，並把 Pi 和外接盒固定在原位，問題就結束了：之前每 40–90 s 掉一次；之後 **9 h 43 min 內 0 次**，USB 裝置編號**停在 30**，掛載後 `dmesg` 沒再出聲，檔案系統 `clean`、`FS Error count 0`。

接著刻意跑一輪耐久測試：以 104 MB/s 寫入 4 GiB，用 291 MB/s 讀回，再跑同時讀寫。裝置編號沒動、沒有新的 I/O error、SSD 最高 43 °C。問題出在**插孔接點和插頭咬合**——線材、橋接器、硬碟都可以排除：SMART 說硬碟健康、電源計數器說它從沒掉過 5 V、`get_throttled` 說主機沒欠壓，而且斷線都發生在閒置、34 °C、所有 quirk 都確認生效的時候。USB2 備援始終沒用上。

`-d sat` 的注意事項和遺失寫入的細節在[診斷：證明是哪一層壞了](docs/diagnosis.zh-TW.md)。

### 這套韌性機制實際換來什麼

它沒有修好硬體。它讓硬體故障在「找出問題的期間」**撐得過去**，這是另一種更有用的性質：

- **17 次自動復原、0 次失敗。** 每一次斷線都由機器自己修好，沒有人動手。
- **作業系統連頓一下都沒有。** root 在 SD 卡上，一顆在單次開機中消失了 27 次的硬碟沒拖垮任何東西：Docker、Home Assistant、Tailscale、SSH 和網路探針都還站著。
- **沒有遺失資料**，原因值得老實說：磁碟區剛好閒置。`data=ordered` 在 journal abort 時會默默丟掉飛行中的 data page。這次是撐過去，還稱不上安全。

<!-- The uncomfortable half. -->
還有一個很容易漏掉的代價：**自動復原會讓硬體故障無聲無息。** 一顆每 90 秒重新列舉一次的硬碟，從外面看像一台正常運作的機器。所以復原機制必須回報它修好的**頻率**，不能只報它修不好的失敗——不然它剛好把你最需要看到的惡化趨勢藏起來。

## 還沒收尾的地方

- 實體上的處理是把插頭重新插好、位置固定。耐久測試撐過了，但這只能算接點處理，還沒真的修好。
- 沒有遺失資料只是因為磁碟區閒置。真的在寫入負載下，`data=ordered` 會丟掉飛行中的 data page，journal replay 救不回來。
- 自動復原會把一顆快死的硬碟藏起來，除非有回報頻率；watcher 有做，單純一行「復原成功」的 log 沒有。
- BCM2835 硬體 watchdog 上限就是 15 秒。照這個上限規劃。
- 機器自己發的警報會跟機器一起死；外送 heartbeat 補上這一段。細節在[監控：別讓警報變成放羊的孩子](docs/monitoring.zh-TW.md)。

## 建置與執行

把每個檔案複製到 [`systemd/README.md`](systemd/README.md) 表格裡的路徑，然後執行：

```
systemctl daemon-reload
systemctl status ssd-recover.timer
udevadm test /sys/bus/usb/devices/2-1 2>&1 | grep -i ssd-recover
findmnt /mnt/ssd
tail -5 /var/lib/ssd-recover.log
```

套用 USB quirk 之前，root 必須已經在 SD 卡上：`usb-harden.sh` 會檢查，不符合就拒絕執行。

## 專案結構

| 路徑 | 內容 |
|---|---|
| `scripts/` | 復原、斷線監看、回報、備份與 USB 強化。 |
| `systemd/` | unit 檔與 udev 規則；安裝路徑在 `systemd/README.md`。 |
| `docs/` | 深入說明：診斷、復原設計、監控。 |

## 授權

MIT，詳見 [LICENSE](LICENSE)。
