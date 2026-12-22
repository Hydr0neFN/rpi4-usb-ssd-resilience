[回到 README](../README.zh-TW.md)

# 復原設計與背後的 bug

## 解法

**角色對調。** root 回到 SD 卡；SSD 降級成 `nofail` 資料掛載點。

```
# /etc/fstab
PARTUUID=<ssd>  /mnt/ssd  ext4  nofail,noatime,x-systemd.device-timeout=10,x-systemd.mount-timeout=20  0 0
/mnt/ssd/var/lib/<app>  /var/lib/<app>  none  bind,nofail,x-systemd.requires=/mnt/ssd  0 0
```

另外在用到資料的服務上加 `RequiresMountsFor=`，避免它在空掛載點上啟動，默默把自己的狀態寫壞。

**設定橋接器 quirk**，直接寫在 kernel command line：

```
usb-storage.quirks=0bda:9210:u    # IGNORE_UAS -> bulk-only transport
usbcore.quirks=0bda:9210:k        # NO_LPM -> stop the U1/U2 negotiation that was failing
usbcore.autosuspend=-1
```

再用 udev 放寬 SCSI 層的 timeout，讓它有時間重試，不要一卡住就放棄：

```
ACTION=="add|change", KERNEL=="sd[a-z]", SUBSYSTEMS=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="9210", \
  RUN+="/bin/sh -c 'echo 180 > /sys/block/%k/device/timeout; echo 60 > /sys/block/%k/device/eh_timeout'"
```

確認生效：

```
usb 2-1: UAS is ignored for this device, using usb-storage instead
usb-storage 2-1:1.0: Quirks match for vid 0bda pid 9210: 800000
```

`U1 failed` 那行就不再出現。套用當天量到的循序讀取約 153 MB/s；隔天同樣是 bulk-only 的耐久測試讀回 291 MB/s，所以 153 只是某一次量到的值，不能代表 bulk-only 會讓速度掉多少。

**後續：** 2026-08-29 我把 `:u`（IGNORE_UAS）拿掉了。掉線原因後來查明是插孔，橋接器從那天起一直跑 UAS。`usb-harden.sh` 目前仍會加上三個參數，不想用 bulk-only 就刪掉那一行。

> **順序很重要。** USB quirk 一定要等 root 離開 SSD 之後再套用。萬一 bulk-only transport 弄壞你的橋接器，而 root 還在上面，機器就開不起來——而你人可能不在現場。

## 三個實測抓到的 bug

這些問題要真的把硬碟拔掉才會出現。在 bus 層模擬就夠：

```
echo 2-1 > /sys/bus/usb/drivers/usb/unbind    # yank
echo 2-1 > /sys/bus/usb/drivers/usb/bind      # plug back in
```

**Bug 1——橋接器不會自己回來。** rebind 之後它會重新列舉（`lsusb` 看得到、`usb-storage` 掛上去、SCSI host 也建好了），然後**區塊裝置永遠不出現**。dmesg 一直卡在：

```
usb 2-1: reset SuperSpeed USB device number 2 using xhci_hcd
```

對 SCSI host 做 rescan（`echo "- - -" > /sys/class/scsi_host/host0/scan`）**沒用**。每次都能一發救回來的是：

```
echo 0 > /sys/bus/usb/devices/2-1/authorized
sleep 4
echo 1 > /sys/bus/usb/devices/2-1/authorized
```

取消授權會逼系統做一次真正的重新列舉，跳出卡在半初始化的 reset 迴圈。這是這份文件裡最有用的一招。

**Bug 2——udev 規則永遠等不到觸發。** 最直覺的觸發條件是區塊裝置：

```udev
ACTION=="add", KERNEL=="sda1", ...        # WRONG
```

但 `sda1` 正是復原要**生出來**的東西。雞生蛋、蛋生雞：規則永遠在等它自己該產生的目標。觸發條件改綁 USB 橋接器，而且 `add` 之外也要匹配 `bind`，因為 driver 層 rebind 送出的事件是 `bind`：

```udev
ACTION=="add|bind|change", SUBSYSTEM=="usb", ATTR{idVendor}=="0bda", ATTR{idProduct}=="9210", \
  TAG+="systemd", ENV{SYSTEMD_WANTS}+="ssd-recover.service"
```

**Bug 3——systemd 的啟動速率限制，偏偏在最需要的時候扯後腿。** 預設 10 秒內最多 5 次。接頭一直抖，一下就超過上限，systemd 接著**拒絕**啟動復原 unit。解法是 `StartLimitIntervalSec=0`，再在腳本裡拿 `flock -n`，讓重疊的觸發自己讓路，不要一起搶同一顆裝置。

## 復原階梯

[`scripts/ssd-recover.sh`](../scripts/ssd-recover.sh)，由 udev 觸發，另有 60 秒 backstop timer：

1. 快速路徑——已經掛載且可寫：有缺的 bind 就補掛，沒有就直接結束。
2. 掛載點還卡著、裝置已經不見 → 先停掉唯一握著 handle 的服務，再 `umount -l`。**不要**用 `fuser -k -m`，那會把 Docker 和其他東西一起帶走。
3. 最多 4 輪：SCSI rescan → `authorized` toggle → driver unbind/rebind（走介面自己的 `driver` 連結，UAS 也適用）。
4. 掛載後**確認沒有變成唯讀**，並跑一次寫入測試。只有這步失敗才跑 `e2fsck -p`；回傳 ≥ 2 就拒絕掛載並發警報。健康的硬碟絕不自動 fsck，連線半死不活的硬碟也絕不貿然 fsck。
5. 重新 bind 資料掛載點，重啟相依服務。

拔除測試中實測、全程無人介入：

```
20:07:20  --- trigger=udev ---
20:07:26  authorized toggle on /sys/bus/usb/devices/2-1
20:07:42  sda1 present after 1 attempt(s)
20:07:42  mounted /mnt/ssd rw -> service restarted -> recovery complete
```

22 秒。斷線期間作業系統完全沒停：root 可寫，Docker、Home Assistant、Tailscale、SSH 和探針都照常運作，systemd 順利卸載那顆死掉的硬碟、沒有殘留殭屍掛載，資料服務也自己停下來，沒有對著空目錄繼續寫。

## 寫死的 port 路徑，差點讓整套機制默默失效

上面講的每一件事都指到 `/sys/bus/usb/devices/2-1`——包括唯一真的能救回這顆橋接器的 `authorized` toggle，以及 `2-1:1.0` 的 usb-storage rebind。這個路徑是**實體 port**。插頭往旁邊挪一格就變成 `2-2`，換到 USB2 port 就變成 `1-1.3`，復原階梯從此默默救不回任何東西。系統不會報任何錯，整套機制就這樣默默失效。

改用 vendor ID 和 product ID 解析裝置：

```bash
# usbdev-rtl9210.sh — print the bridge's sysfs path, wherever it is plugged in
for d in /sys/bus/usb/devices/*; do
  [ -f "$d/idVendor" ] || continue
  [ "$(cat "$d/idVendor")" = "0bda" ] || continue
  [ "$(cat "$d/idProduct")" = "9210" ] || continue
  echo "$d"; exit 0
done
exit 1
```

```bash
USBDEV=$(/usr/local/sbin/usbdev-rtl9210.sh) || USBDEV=/sys/bus/usb/devices/2-1
USBIF="$(basename "$USBDEV"):1.0"      # for the usb-storage unbind/bind
```

（這是八月的寫法。`|| ...2-1` 這個 fallback 在 2026-09-15 已經從 `ssd-recover.sh` 拿掉，見本頁最後；`ssd-linkwatch.sh` 裡還留著。）

既然都查到這裡，順便把整組設定掃一遍，看還有沒有同類的 bug。在這台機器上，udev 規則本來就綁 `idVendor`/`idProduct`、`fstab` 用 `PARTUUID`、`cmdline.txt` 的 kernel quirk 也綁 `0bda:9210`——全都跟 port 無關。只有兩支腳本寫死了插孔，這種東西平常完全看不出來，直到哪天你為了別的事重新插線才會踩到。

## 續集：第二個寫死的地方是裝置名稱（2026-09-15）

上一節我還在慶幸，趕在有人動插頭之前就把 `2-1` 換成動態解析。結果同一個 bug 還有另一面，這次沒提早抓到，害服務降級了五小時。

一次普通的斷線。硬碟三秒後就回來，健康得很：SMART reallocated 0、pending 0、uncorrectable 0；ext4 重放 journal，`e2fsck -p` 判定 clean。但它**回來時換了名字**。

```
the filesystem was still mounted when the link dropped
  → the dying device kept its sd index
    → on re-enumeration the kernel had to hand out the next letter
   /dev/sda1  ──────────────────────────────────>  /dev/sdb1
```

`ssd-recover.sh` 第 16 行寫著 `DEV=/dev/sda1`。它找不到硬碟，判定硬碟死了，接著就盡責地做它該做的事：對著一顆健康的硬碟，每 60 秒把 USB port deauthorize／reauthorize 一次，整整五小時。129 次失敗、1 次成功。而且**硬碟就是被這樣反覆重置，才一直穩定不下來**——復原機制變成了故障本身，這是本文件第三次記錄到同一個模式。

`fstab` 用 PARTUUID，所以掛載這一側從來沒問題。有問題的是每一支問「硬碟在不在」的腳本。修法跟 `usbdev-rtl9210.sh` 是同一招，只是這次動態解析的是裝置名稱：

```bash
# ssd-dev.sh — resolve this drive's CURRENT /dev name. Never assume sda.
#   ssd-dev.sh part  -> partition (mount, dumpe2fs, e2fsck)
#   ssd-dev.sh disk  -> whole disk (smartctl)
PARTUUID=<your PARTUUID>
BYID=/dev/disk/by-id/usb-Realtek_RTL9210B-CG_<serial>-0:0

part=$(readlink -f "/dev/disk/by-partuuid/$PARTUUID" 2>/dev/null)
[ -b "$part" ] || part=$(readlink -f "${BYID}-part1" 2>/dev/null)
[ -b "$part" ] || part=$(blkid -c /dev/null -t "PARTUUID=$PARTUUID" -o device | head -1)
```

三層 fallback 有它的道理：udev 的 symlink 在重新列舉後會慢半拍，而 `blkid` 不加 `-c /dev/null` 會去讀 `/etc/blkid.tab` 快取，回傳上一輪列舉的裝置節點。

全面掃下來找到六處：`ssd-recover.sh`、`ssd-report.sh`、`ssd-linkwatch.sh`、`ssd-soak.sh`、`root-backup.sh`，還有降級開機時把 SSD 踢下 bus 的 `degraded-notify.service`。跟 port 路徑一樣，平常看不出來，出事那天才會發現。

### 硬碟沒事，問題在還握著舊 mount 的行程

這裡還冒出第二個獨立問題，跟裝置名稱無關：**復原腳本還以為自己該管的只有那些，清單早就過時了。**

`ssd-recover.sh` 寫在「把熱資料搬上 SSD」之前，所以它只知道要重新 bind `/var/lib/qbt`。後來 fstab 又加了三個 bind，腳本一直沒跟著更新。硬碟是回來了，服務要找資料的位置還是空的。

更麻煩的是：**斷線當下正握著那個 mount 的行程，就算主機重新掛載了也救不回來。**

```
docker (Home Assistant)
  └─ binds are resolved at container start
     └─ after the host remounts, the container still holds a dead view
        └─ recorder loops on sqlite3.OperationalError: unable to open database file
        └─ fix: docker restart homeassistant

rootless podman (UniFi OS Server) — worse
  └─ the pause process pins its own mount namespace
     └─ a new podman client JOINS that surviving namespace
        └─ /proc/<pid>/mountinfo:  8:1 … /dev/sda1 rw,shutdown   ← dead
           while the host is already on  8:17 … /dev/sdb1 rw      ← live
        └─ so restarting the unit only ever produces
           faccessat …/libpod/bolt_state.db: input/output error
```

rootless podman 這條要照順序拆：`systemctl stop` → `loginctl terminate-user` → `pkill -9 -u` → **`loginctl enable-linger`**（`terminate-user` 會把 lingering 的 user manager 一起帶走，少了這步 podman 會改抱怨 *no systemd user session available*）→ `reset-failed` → `start`。另外，沒收掉的 `pasta` 會一直佔著對外 port，不殺掉新的實例就綁不上。

### 復原機制要有退避

真正的教訓在於：**沒有退避（backoff）的復原階梯，會把一次性故障放大成持續性故障**，名字會變只是導火線。現在的行為：

- 連續失敗 5 次後，每 10 次才動用 1 次重手段（`authorized` toggle／driver rebind）。便宜的重新掛載檢查每次都跑。
- `alert()` 限流 30 分鐘一則——真的死掉的硬碟不該整晚每 60 秒推一則通知。
- 重啟相依服務限流 10 分鐘一輪，否則一個因為自己原因起不來的服務會變成 restart storm。

另外有三個 bug 是做了 adversarial review 才抓到的，值得單獨列出來，因為它們都屬於「編譯過、跑得動、什麼都不報」的那一類：

- **`flock` 要在 log rotation 之前拿。** 原本的順序是先 `exec >> "$LOG"` 再輪替，而輪替是 `mv`——stdout 已經指著舊 inode，這一 mv 就把它換掉，那次執行後面每一行都寫進已經 unlink 的空間。事後找不到，當下也不會報錯。
- **`unbind`／`bind` 要走裝置自己的 `driver` symlink，不能寫死 `usb-storage`。** 這顆橋接器已經在 UAS 上好幾週，那一步一直在往不存在的路徑寫，默默什麼都沒做。
- **找不到橋接器時，不要退回猜測的 port。** 原本寫 `|| echo /sys/bus/usb/devices/2-1`；那個插孔現在插著別的裝置，這個 fallback 只會把無關的裝置踢掉，SSD 照樣救不回來。這時直接跳過重置這一步。
