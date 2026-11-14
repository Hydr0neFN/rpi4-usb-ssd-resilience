[回到 README](../README.zh-TW.md)

# 診斷：證明是哪一層壞了

## 軟體解法失效的時候

切換兩週後，同一台主機又開始掉硬碟——這次 root 安全地在 SD 卡上、上面每個 quirk 都確認生效、硬碟完全閒置。警報寫著「I/O error delta 12」。這個數字只告訴你有東西壞了，沒說壞在哪。

能定案的特徵在 `dmesg`：

```
usb 2-1: USB disconnect, device number 6
usb 2-1: new SuperSpeed USB device number 7 using xhci_hcd   <- 0.3 s later
```

**先 disconnect、接著重新列舉**的現象，不是 command timeout、UAS 或 link-power-management 失敗。這幾種狀況都不會讓裝置 detach。實體路徑上的某個環節——接頭、線材或橋接器本身——真的把連結弄斷了。kernel 參數救不了，別再找了。

剩下兩種實體故障，要換的零件完全不同：

| | 硬碟掉了 5 V | 資料連結斷了，硬碟還有電 |
|---|---|---|
| 元凶 | 電源接點、線材阻抗、主機供電上限 | SuperSpeed 線對：接頭磨損、線材品質、橋接器 |
| 解法 | 帶電源的 hub、更短更粗的線 | 重新插、換 port、USB 2.0、換外接盒 |

**SMART 可以直接告訴你是哪一種，不用花錢。** 屬性 `12 Power_Cycle_Count` 和 `192 Power-Off_Retract_Count` 只有在硬碟真的斷電時才會增加。每次斷線的當下取樣：

```
smartctl -A -d sat /dev/sda | awk '$1==12||$1==192||$1==194'
```

在這台機器的十次斷線中，兩個計數器都**沒動**——同一天晚上兩次刻意拔掉實體線，`Power_Cycle_Count` 從 **2867 → 2869**。計數器正常；這些斷線從頭到尾都沒讓硬碟斷電。結論：SuperSpeed 訊號完整性，供電軌可以排除。

這也決定了解法的順序。另一個 USB3 port 值得試一次，因為它換了接頭接觸面，但控制器和線都一樣。**改用 USB 2.0 port 才是真的升級**：USB2 不走 SuperSpeed 線對，跑 480 Mb/s 而不是 5 Gb/s，訊號餘裕大上好幾個數量級。用 ~150 MB/s 換 ~40 MB/s。對媒體或備份碟來說很划算——在這裡，每週一次 20 GB 備份從 3 分鐘變成 10 分鐘。USB2 也斷的話，外接盒死了，換掉。

`-d sat` 有個小提醒：RTL9210B 同時支援 NVMe 和 SATA 硬碟，smartmontools 會先猜 NVMe。如果 `-d sntrealtek`、`-d sntasmedia`、`-d auto` 都失敗並跳出 `unsupported scsi opcode`，橋接器後面就是一條 **SATA** M.2，只有 `-d sat` 能用。

### 沒錯，那些寫入真的掉了

`Buffer I/O error on dev sda1 ... lost async page write` 的意思是寫入**被丟掉，沒有重試**；每次斷線還伴隨 `Aborting journal` 和 `JBD2: I/O error when updating journal superblock`。這次沒事只是因為磁碟區閒置：每個遺失的 block 都是 ext4 metadata，下次掛載時 `EXT4-fs (sda1): recovery complete` 重放掉，`dumpe2fs -h` 還是回報 `state: clean`、`FS Error count 0`。

不要當成沒事。真的在寫入負載下，`data=ordered` 會默默丟掉飛行中的 *data* page——journal replay 救不回來。一顆每 90 秒重新列舉一次的硬碟不是「自我修復」，它只是還沒被要求寫重要資料。

## 答案在插孔

把外接盒換到同一台主機的另一個 USB3 port，並把 Pi 和外接盒固定在原位，問題就結束了：

| | 之前 | 之後 |
|---|---|---|
| 斷線 | 每 40–90 s 一次 | **9 h 43 min 內 0 次** |
| USB 裝置編號 | 五小時內從 3 走到 10 | **停在 30** |
| `dmesg` | 每分鐘一次 disconnect | 掛載後沒有新訊息 |
| 檔案系統 | 每次斷線都重放 journal | `clean`、`FS Error count 0` |

接著刻意跑一輪耐久測試，因為「閒置時不掉」對 bus 來說證明不了什麼：以 104 MB/s 寫入 4 GiB，用 291 MB/s 讀回，再跑同時讀寫。裝置編號沒動、沒有新的 I/O error、SSD 最高 43 °C。持續負載下連結撐住了。

所以問題是**插孔接點和插頭咬合**——線材、橋接器、硬碟都可以排除。這是所有可能答案裡最不有趣的一個，但還是值得走完整套診斷階梯，因為每個更省事的解釋都已經被證據排除，不是靠猜：SMART 說硬碟健康、電源計數器說它從沒掉過 5 V、`get_throttled` 說主機沒欠壓，而且斷線都發生在閒置、34 °C、所有 quirk 都確認生效的時候。USB2 備援始終沒用上。
