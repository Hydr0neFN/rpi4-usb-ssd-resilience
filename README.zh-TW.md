[English](README.md) · **繁體中文**

# 在 Raspberry Pi 4 上跟一顆接觸不良的 USB SSD 共存

我的網路探針主機只要桌子被晃到就當機。root 檔案系統放在 USB SSD 上，接頭瞬斷一下，整台機器連同「剛剛發生什麼事」的 log 一起倒。現在 root 改放 SD 卡，SSD 掉了 Pi 會自己把它救回來（拔除測試中全程免動手，22 秒）。這個 repo 收錄了復原用的腳本，以及完整的診斷過程。

硬體：RPi 4、DietPi on Debian 13，USB SSD 的橋接晶片是 **Realtek RTL9210B-CG**（`0bda:9210`）。

![復原紀錄：到 2026-08-28 為止 17 次全部成功；2026-09-15 同一支腳本先失敗 129 次才成功 1 次](docs/img/recovery-runs.png)

## root 不該放在會掉的硬碟上

真正的弱點是系統配置。接頭鬆動，代價應該只是少一個掛載點；root 放在 SSD 上，每次閃斷都致命。當時另外三件事看起來也有問題：

- 橋接器跑在 UAS 上，沒設任何 quirk，而這個組合在 Pi 4 上向來以容易卡住出名。
- 每次開機都看到 `usb 2-1: enable of device-initiated U1 failed`，USB3 的 link power management 協商失敗。
- DietPi 的 `/var/log` 是 50 MB 的 tmpfs，persistent journal 又放在 SSD 上，硬碟一掉，掉線的紀錄跟著沒了。

這幾項沒有一項被證實是元兇。追偶發性的儲存問題，**先確認 log 寫在哪裡**。

所以我把兩邊角色對調（2026-08-27）：root 搬到 SD 卡，SSD 變成 `nofail` 資料掛載點，用到它的服務加上 `RequiresMountsFor=`，USB quirk 等 root 離開 SSD 才套用。fstab、quirk 和 udev 規則都在[復原設計與背後的 bug](docs/recovery.zh-TW.md)。

## 接著我故意把硬碟拔掉

在 bus 層把裝置 unbind，抓到三個平常跑不出來的 bug：

1. **橋接器自己回不來。** 它重新列舉之後一直印 `reset SuperSpeed USB device`，區塊裝置始終沒出現。SCSI rescan 沒有用。把 `authorized` 寫 0 再寫 1，我試的每一次都救得回來。
2. **udev 規則永遠不會觸發。** 原本是等 `sda1` 出現才觸發，偏偏 `sda1` 要復原成功後才會出現。現在比對的是橋接器本身，`add`、`bind`、`change` 都算。
3. **systemd 會直接不幫你啟動。** 接頭一直抖，很快就超過預設的「10 秒內啟動 5 次」，所以 unit 要設 `StartLimitIntervalSec=0`，腳本裡用 `flock -n` 擋掉重疊的執行。

## 是斷電還是斷訊？SMART 知道

當天晚上（2026-08-27 到 28）硬碟又開始掉。這時 root 已經搬到 SD 卡，不受影響；硬碟閒著沒事，最嚴重時每 40 到 90 秒掉一次。`dmesg` 裡是一次 disconnect，0.3 秒後重新列舉，所以一定是實體路徑上有東西斷了。要換哪個零件，取決於硬碟有沒有斷電，而 SMART 有在計數：

```mermaid
flowchart TD
  A["dmesg：USB disconnect，接著出現新的裝置編號"] --> B{"SMART 12 / 192 有增加？"}
  B -- 有 --> P["硬碟的 5 V 斷過：接點、線材、供電"]
  B -- 沒有 --> L["資料連結斷掉：重插、換 port、USB 2.0、換外接盒"]
```

```
smartctl -A -d sat /dev/sda | awk '$1==12||$1==192||$1==194'
```

掉線十次，`Power_Cycle_Count` 和 `Power-Off_Retract_Count` 一次都沒動。同一晚我刻意拔線兩次，`Power_Cycle_Count` 從 **2867 → 2869**，計數器是準的。問題在資料連結。

我把外接盒換到另一個 USB3 port，並把 Pi 和外接盒固定住：

| | 之前 | 之後（前 9 h 43 min） |
|---|---|---|
| 斷線 | 每 40–90 s 一次 | 0 次 |
| USB 裝置編號 | 五小時內從 3 跳到 10 | 一直是 30 |
| 檔案系統 | 每次斷線都重放 journal | `clean`、`FS Error count 0` |

接著跑耐久測試（以 104 MB/s 寫入 4 GiB、291 MB/s 讀回，再讀寫同時進行），通過，SSD 最高 43 °C。結論是插孔接點和插頭咬合不良。2026-09-15 又斷線一次，這回卡在復原腳本的一個問題，拖了很久才恢復。排除過程見[診斷](docs/diagnosis.zh-TW.md)。

改版後兩天（2026-08-29）我也把停用 UAS 的 quirk 拿掉了：掉線是插孔造成的，跟 UAS 無關。橋接器從那天起一直跑 UAS。

## 斷線五小時：腳本寫死了裝置名稱

2026-09-15，連結斷了一次。硬碟三秒就回來，狀態正常，但舊的掛載還占著 `sda`，SSD 於是以 **`sdb`** 的身分回來。`ssd-recover.sh` 把 `/dev/sda1` 寫死，認定硬碟掛了，每 60 秒重置一次 USB port，持續五小時。復原失敗 129 次，成功 1 次。硬碟遲遲穩定不下來，就是被這樣反覆重置害的。

同時還冒出兩個問題：腳本只會掛回四個 bind mount 中的一個；握著舊掛載的 container 要重啟才看得到新的。修法是用 PARTUUID 找裝置（[`ssd-dev.sh`](scripts/ssd-dev.sh)）、每個 bind 都掛回、重啟握著掛載的服務，加上退避。

## 現在的流程

```mermaid
flowchart TD
  U["udev：橋接器 0bda:9210 出現"] --> S["ssd-recover.sh（flock -n）"]
  T["timer，每 60 秒"] --> S
  S --> H{"已掛載且可寫？"}
  H -- 是 --> B["缺的 bind 補掛，結束"]
  H -- 否 --> M["停 qbittorrent，lazy unmount 舊掛載"]
  M --> R["最多 4 輪：rescan、authorized toggle、driver rebind"]
  R --> F["掛載加寫入測試；失敗才跑 e2fsck -p"]
  F --> D["掛回資料 bind，重啟相依服務"]
```

連續失敗 5 次之後，每 10 次執行只有 1 次會去動 USB port。log 寫在 SD 卡。旁邊還有三支：

- [`ssd-linkwatch.sh`](scripts/ssd-linkwatch.sh) 每 30 秒看一次 USB 裝置編號，掉線當下記錄 SMART 電源計數器，一小時掉 3 次就發警報。
- [`ssd-report.sh`](scripts/ssd-report.sh) 隨時可查的報告，每日摘要在沒事的日子不出聲。
- [`heartbeat.sh`](scripts/heartbeat.sh) 定時往機器外面打卡，沒打卡本身就是警報。

警報為什麼這樣設計（包括健康檢查讓備份停擺的那一次），寫在[監控：別讓警報變成放羊的孩子](docs/monitoring.zh-TW.md)。

## 拿去用

這些是我主機上的檔案，跑之前先讀過。

1. 先把 root 搬離 SSD，否則 `usb-harden.sh` 會拒絕執行。
2. 填好 `scripts/ssd-dev.sh` 裡的 `PARTUUID` 和 `BYID`。公開版這兩個值放的是佔位字串，不填的話腳本連語法檢查都過不了。
3. 橋接器不同的話，改掉 udev 規則、`usbdev-rtl9210.sh`、`usb-harden.sh` 裡的 `0bda:9210`。`ssd-recover.sh` 和 `heartbeat.sh` 的 bind 清單也要改。
4. `usb-harden.sh` 目前仍會加上 `usb-storage.quirks=0bda:9210:u`（bulk-only）。不需要就刪掉那一行。
5. 照 [`systemd/README.md`](systemd/README.md) 的表格放好檔案，然後：

```sh
udevadm control --reload
systemctl daemon-reload
systemctl enable --now ssd-recover.timer ssd-linkwatch.timer ssd-report.timer
findmnt /mnt/ssd
tail -5 /var/lib/ssd-recover.log
```

## 還沒解決的事

- 實際做的只是把插頭重插、位置固定。硬體問題軟體修不了。
- 2026-08-28 沒掉資料，純粹因為磁碟剛好閒著。如果當時正在寫入，`data=ordered` 下還沒寫進磁碟的 data page 會遺失，journal replay 救不回來。只能說撐得過，稱不上安全。
- 自動復原會讓硬體故障變得無聲無息，除非有人回報發生頻率。
- BCM2835 硬體 watchdog 上限大約 15 秒，照這個數字規劃。

`scripts/` 放復原、監看、回報、備份和 USB 設定用的腳本；`systemd/` 是 unit 檔和 udev 規則；`docs/` 是詳細版。MIT 授權，見 [LICENSE](LICENSE)。
