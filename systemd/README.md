[English](README.en.md) · **繁體中文**

# unit 檔與 udev 規則

這裡收錄的是直接從跑這套儲存裝置防故障機制的那台機器上抓下來的**實際設定檔**。因為每個檔案在 Linux 系統中的安裝路徑各不相同，在此統一攤平放在同一個目錄。請參考下表將檔案複製到對應位置，並執行 `systemctl daemon-reload`。

| 檔名 | 安裝到 |
|---|---|
| `ssd-recover.service` / `ssd-recover.timer` | `/etc/systemd/system/`——USB 磁碟復原，加上每 60 秒一次的保底檢查 |
| `98-rtl9210-recover.rules` | `/etc/udev/rules.d/`——橋接器一被系統偵測到就觸發復原 |
| `99-rtl9210-timeout.rules` | `/etc/udev/rules.d/`——給這顆橋接器較長的 SCSI timeout |
| `systemd-system.conf.d-10-watchdog.conf` | `/etc/systemd/system.conf.d/10-watchdog.conf` |
| `ssd-linkwatch.service` / `ssd-linkwatch.timer` | `/etc/systemd/system/`——斷線監看，每 30 秒 |
| `ssd-report.service` / `ssd-report.timer` | `/etc/systemd/system/`——每天 09:07 的摘要 |
| `degraded-notify.service` | `/etc/systemd/system/`——只用於從 SD 備份降級開機（要有 `/run/initramfs/degraded-boot`，這個 repo 裡沒有東西會建立它） |
| `../scripts/*.sh` | `/usr/local/sbin/`，加執行權限——unit 和腳本都用這個路徑呼叫 |

## 啟用之前務必確認

- **先改 `ssd-dev.sh`：** `PARTUUID` 和 `BYID` 是佔位字串，不填的話腳本連語法都過不了。
- **udev 規則寫死了 `0bda:9210`**（Realtek RTL9210）。請改成你自己橋接器的 ID，或者如果你的碟不是 USB 就直接刪掉這兩條規則。
- `ssd-recover.sh` 與 `root-backup.sh` 會呼叫 `/usr/local/sbin/ha-alert.sh`（Home Assistant 通知）與 `/usr/local/sbin/io-health.sh`（SMART / dmesg 檢查）。`ha-alert.sh` 放在 `../scripts/`；`io-health.sh` 是主機專屬的，**沒有包含在 repo 裡**——跑 `root-backup.sh` 之前要自己補一支，或把那一行刪掉。
- `heartbeat.sh` 在這裡沒有對應的 unit，需要 `/etc/heartbeat.url` 和你自己的 timer。
- `root-backup.sh` 假設的佈局寫在 [`../README.md`](../README.md)：root 在 SD 卡、USB 碟以 `nofail` 掛在 `/mnt/ssd`。不符合就會拒絕執行，但跑之前務必先看過腳本——它用的是 `rsync --delete`，而目的地上還放著正在使用中的資料。
- `root-backup.sh` 會先拿 `flock /run/ssd-recover.lock` 鎖，避免 60 秒的復原 timer 在 rsync 中途把碟卸載掉。

## 安裝後的檢查

```sh
systemctl status ssd-recover.timer
udevadm test /sys/bus/usb/devices/2-1 2>&1 | grep -i ssd-recover
findmnt /mnt/ssd
tail -5 /var/lib/ssd-recover.log
```

**`ssd-recover.timer` 狀態為 active (waiting)、`findmnt` 能看到 `/mnt/ssd` 掛載** → 正常運作。
**`findmnt` 找不到掛載點或 `udevadm` 沒有匹配到規則** → 規則未生效或 USB 裝置路徑與 ID 不符，請確認 `/sys/bus/usb/devices/` 下的實際拓撲。
